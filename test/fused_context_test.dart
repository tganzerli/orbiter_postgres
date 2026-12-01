/// `withTenantTransactionOn(fuseContext: true)`: the tenant context rides the
/// first statement of the body (or the COMMIT) in one batch, and a failure of
/// the context is still an [RlsContextException] that nothing commits past.
///
/// The fake models what the server does with a batch under one Sync: the
/// statements run in order, the first failure stops the rest and is reported
/// with its index, and every send is one round-trip.
library;

import 'dart:convert';

import 'package:orbiter_postgres/orbiter_postgres.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:test/test.dart';

final class _FakeResultSet implements PostgresResultSet {
  _FakeResultSet(this.sql);

  final String sql;
  bool released = false;

  @override
  void release() => released = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A unit of work with every capability of `PostgresUnitOfWork` that the
/// fused mode uses.
final class _BatchUow
    implements
        UnitOfWork<PostgresQueryExecutorContract>,
        PostgresQueryExecutorContract,
        PostgresBatchExecutor,
        PostgresCommitWithLeading {
  final calls = <String>[];

  /// One entry per round-trip: the statements sent together.
  final trips = <List<String>>[];
  final params = <String, List<Param>>{};

  /// A statement whose SQL contains this text fails on the server.
  String? failOn;

  /// Thrown by the next send before anything goes out (a malformed
  /// parameter, a refused dispatch): no index, nothing recorded. One-shot.
  Object? sendError;
  bool _active = false;

  @override
  bool get isActive => _active;

  @override
  PostgresQueryExecutorContract get executor {
    if (!_active) throw TransactionStateError('no active transaction');
    return this;
  }

  @override
  Future<void> begin() async {
    calls.add('begin');
    _active = true;
  }

  List<PostgresResultSet> _send(List<PgBatchQuery> qs) {
    final pre = sendError;
    if (pre != null) {
      sendError = null;
      throw pre;
    }
    trips.add([for (final q in qs) q.sql]);
    final out = <PostgresResultSet>[];
    for (var i = 0; i < qs.length; i++) {
      params[qs[i].sql] = qs[i].params;
      final fail = failOn;
      if (fail != null && qs[i].sql.contains(fail)) {
        throw PgBatchQueryFailedException(i, qs[i].sql, 'boom');
      }
      out.add(_FakeResultSet(qs[i].sql));
    }
    return out;
  }

  @override
  Future<PostgresResultSet> execute(
    String sql, {
    List<Param> params = const [],
    bool binaryResult = false,
  }) async {
    try {
      return _send([PgBatchQuery(sql, params)]).single;
    } on PgBatchQueryFailedException catch (e) {
      throw QueryFailedException(e.sql, e.serverMessage);
    }
  }

  @override
  Future<List<PostgresResultSet>> executeBatch(List<PgBatchQuery> queries,
          {bool binaryResult = false}) async =>
      _send(queries);

  @override
  Future<PostgresResultSet> commitWithLeading(
      List<PgBatchQuery> leading, PgBatchQuery last,
      {bool binaryResult = false}) async {
    if (!_active) throw TransactionStateError('no active transaction');
    calls.add('commitWithLeading');
    _active = false;
    final sets = _send([...leading, last, const PgBatchQuery('COMMIT')]);
    return sets[leading.length];
  }

  @override
  Future<void> commit() async {
    calls.add('commit');
    trips.add(['COMMIT']);
    _active = false;
  }

  @override
  Future<void> rollback() async {
    calls.add('rollback');
    _active = false;
  }

  @override
  Future<void> close() async {
    if (!_active) return;
    calls.add('close');
    _active = false;
  }
}

/// No batch capability: the fused mode falls back to the context on its own.
final class _PlainUow
    implements
        UnitOfWork<PostgresQueryExecutorContract>,
        PostgresQueryExecutorContract {
  final executed = <String>[];
  bool _active = false;

  @override
  bool get isActive => _active;

  @override
  PostgresQueryExecutorContract get executor => this;

  @override
  Future<void> begin() async => _active = true;

  @override
  Future<PostgresResultSet> execute(String sql,
      {List<Param> params = const [], bool binaryResult = false}) async {
    executed.add(sql);
    return _FakeResultSet(sql);
  }

  @override
  Future<void> commit() async {
    executed.add('COMMIT');
    _active = false;
  }

  @override
  Future<void> rollback() async => _active = false;

  @override
  Future<void> close() async => _active = false;
}

const _ctx = r'SELECT set_config($1, $2, true)';

List<String> _values(List<Param> params) =>
    [for (final p in params) utf8.decode(p.encode()!)];

void main() {
  late _BatchUow uow;

  UnitOfWork<PostgresQueryExecutorContract> factory() => uow;

  setUp(() => uow = _BatchUow());

  test('first execute: context and statement in one round-trip', () async {
    await withTenantTransactionOn(factory, 't1', (tx) async {
      (await tx.executor.execute(r'SELECT a FROM t WHERE id = $1',
              params: [Param.int4(1)]))
          .release();
      (await tx.executor.execute('SELECT b FROM t')).release();
    }, fuseContext: true);
    expect(uow.trips, [
      [_ctx, r'SELECT a FROM t WHERE id = $1'],
      ['SELECT b FROM t'],
      ['COMMIT'],
    ]);
    expect(_values(uow.params[_ctx]!), ['app.tenant_id', 't1']);
  });

  test('the context result set is released, the statement one returned',
      () async {
    late PostgresResultSet rs;
    await withTenantTransactionOn(factory, 't1', (tx) async {
      rs = await tx.executor.execute('SELECT 1');
    }, fuseContext: true);
    expect((rs as _FakeResultSet).sql, 'SELECT 1');
    expect((rs as _FakeResultSet).released, isFalse);
  });

  test('local settings ride the same context statement', () async {
    await withTenantTransactionOn(factory, 't1', (tx) async {
      (await tx.executor.execute('SELECT 1')).release();
    }, localSettings: {'app.actor': 'u9'}, fuseContext: true);
    final ctx = uow.trips.first.first;
    expect(ctx, contains(r'set_config($3, $4, true)'));
    expect(
        _values(uow.params[ctx]!), ['app.tenant_id', 't1', 'app.actor', 'u9']);
  });

  test('context fails: RlsContextException, the statement never ran, rollback',
      () async {
    uow.failOn = 'set_config';
    var reached = false;
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        await tx.executor.execute('INSERT INTO t VALUES (1)');
        reached = true;
      }, fuseContext: true),
      throwsA(isA<RlsContextException>()
          .having((e) => e.tenantId, 'tenant', 't1')
          .having((e) => e.cause, 'cause', isA<PgBatchQueryFailedException>())),
    );
    expect(reached, isFalse);
    expect(uow.calls, ['begin', 'close']);
    expect(uow.trips, [
      [_ctx, 'INSERT INTO t VALUES (1)'],
    ]);
  });

  test(
      'context fails and the body catches it: still RlsContextException, '
      'no COMMIT', () async {
    uow.failOn = 'set_config';
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        try {
          await tx.executor.execute('SELECT 1');
        } on Object {
          return 'swallowed';
        }
        return 'ok';
      }, fuseContext: true),
      throwsA(isA<RlsContextException>()),
    );
    expect(uow.calls, isNot(contains('commit')));
    expect(uow.trips.expand((t) => t), isNot(contains('COMMIT')));
  });

  test('context fails and the body throws another error: RlsContextException',
      () async {
    uow.failOn = 'set_config';
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        try {
          await tx.executor.execute('SELECT 1');
        } on Object {
          throw StateError('mapped by the body');
        }
      }, fuseContext: true),
      throwsA(isA<RlsContextException>()),
    );
  });

  test('the statement fails: its error, not RlsContextException', () async {
    uow.failOn = 'INSERT';
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        await tx.executor.execute('INSERT INTO t VALUES (1)');
      }, fuseContext: true),
      throwsA(isA<PgBatchQueryFailedException>()
          .having((e) => e.index, 'index', 0)
          .having((e) => e, 'not context', isNot(isA<RlsContextException>()))),
    );
    expect(uow.calls, ['begin', 'close']);
  });

  test('first operation is executeBatch: context ahead, indices preserved',
      () async {
    late List<PostgresResultSet> sets;
    await withTenantTransactionOn(factory, 't1', (tx) async {
      sets = await (tx.executor as PostgresBatchExecutor).executeBatch(
          const [PgBatchQuery('SELECT a'), PgBatchQuery('SELECT b')]);
    }, fuseContext: true);
    expect(uow.trips.first, [_ctx, 'SELECT a', 'SELECT b']);
    expect([for (final s in sets) (s as _FakeResultSet).sql],
        ['SELECT a', 'SELECT b']);

    uow = _BatchUow()..failOn = 'SELECT b';
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        await (tx.executor as PostgresBatchExecutor).executeBatch(
            const [PgBatchQuery('SELECT a'), PgBatchQuery('SELECT b')]);
      }, fuseContext: true),
      throwsA(isA<PgBatchQueryFailedException>()
          .having((e) => e.index, 'index as the caller numbered it', 1)),
    );
  });

  test('first operation is executeAndCommit: context, statement, COMMIT in one',
      () async {
    await withTenantTransactionOn(factory, 't1', (tx) async {
      (await tx.executeAndCommit('SELECT trail()')).release();
    }, fuseContext: true);
    expect(uow.trips, [
      [_ctx, 'SELECT trail()', 'COMMIT'],
    ]);
    expect(uow.calls, ['begin', 'commitWithLeading']);
  });

  test(
      'executeAndCommit as first operation, context fails: '
      'RlsContextException, nothing committed', () async {
    uow.failOn = 'set_config';
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        (await tx.executeAndCommit('SELECT trail()')).release();
      }, fuseContext: true),
      throwsA(isA<RlsContextException>()),
    );
  });

  test(
      'executeAndCommit as first operation, statement fails: index 0, '
      'not RlsContextException', () async {
    uow.failOn = 'trail';
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        (await tx.executeAndCommit('SELECT trail()')).release();
      }, fuseContext: true),
      throwsA(isA<PgBatchQueryFailedException>()
          .having((e) => e.index, 'index', 0)),
    );
  });

  test('empty body: context with the COMMIT, one round-trip', () async {
    await withTenantTransactionOn(factory, 't1', (tx) async {},
        fuseContext: true);
    expect(uow.trips, [
      [_ctx, 'COMMIT'],
    ]);
  });

  test('empty body, context fails: RlsContextException', () async {
    uow.failOn = 'set_config';
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {}, fuseContext: true),
      throwsA(isA<RlsContextException>()),
    );
  });

  test('body throws before any statement: nothing sent, rollback', () async {
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        throw StateError('early');
      }, fuseContext: true),
      throwsA(isA<StateError>()),
    );
    expect(uow.trips, isEmpty);
    expect(uow.calls, ['begin', 'close']);
  });

  test('setRollbackOnly with nothing sent: nothing sent, rollback', () async {
    await withTenantTransactionOn(factory, 't1', (tx) async {
      tx.setRollbackOnly();
    }, fuseContext: true);
    expect(uow.trips, isEmpty);
  });

  for (final (name, error) in [
    (
      'a refused dispatch (no index)',
      QueryFailedException('SELECT 1', 'libpq refused to send query (batch)')
    ),
    ('a malformed parameter', ArgumentError('malformed uuid')),
  ]) {
    test(
        'first send fails with $name and the body catches it: nothing else '
        'goes out, RlsContextException, no COMMIT', () async {
      uow.sendError = error;
      Object? second;
      await expectLater(
        withTenantTransactionOn(factory, 't1', (tx) async {
          try {
            await tx.executor.execute('SELECT 1');
          } on Object catch (e) {
            expect(e, same(error),
                reason: 'the caller gets the original error');
          }
          try {
            await tx.executor.execute('INSERT INTO t VALUES (1)');
          } on Object catch (e) {
            second = e;
          }
          try {
            await (tx.executor as PostgresBatchExecutor)
                .executeBatch(const [PgBatchQuery('SELECT 2')]);
          } on Object {
            // also refused
          }
          return 'returned';
        }, fuseContext: true),
        throwsA(isA<RlsContextException>()
            .having((e) => e.cause, 'cause', same(error))),
      );
      expect(second, isA<RlsContextException>());
      expect(uow.trips, isEmpty, reason: 'no statement without the context');
      expect(uow.calls, ['begin', 'close']);
    });

    test('first send fails with $name: executeAndCommit after it is refused',
        () async {
      uow.sendError = error;
      await expectLater(
        withTenantTransactionOn(factory, 't1', (tx) async {
          try {
            await tx.executor.execute('SELECT 1');
          } on Object {
            // caught
          }
          (await tx.executeAndCommit('SELECT trail()')).release();
        }, fuseContext: true),
        throwsA(isA<RlsContextException>()),
      );
      expect(uow.trips, isEmpty);
      expect(uow.calls, isNot(contains('commitWithLeading')));
    });
  }

  test('context fails (index 0): a later statement is refused, not sent',
      () async {
    uow.failOn = 'set_config';
    Object? second;
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        try {
          await tx.executor.execute('SELECT 1');
        } on Object {
          // caught
        }
        try {
          await tx.executor.execute('SELECT 2');
        } on Object catch (e) {
          second = e;
        }
      }, fuseContext: true),
      throwsA(isA<RlsContextException>()),
    );
    expect(second, isA<RlsContextException>());
    expect(uow.trips, [
      [_ctx, 'SELECT 1'],
    ]);
  });

  test(
      'concurrent first use, the first fails before sending: the second '
      'never goes out without the context', () async {
    uow.sendError = ArgumentError('malformed uuid');
    final results = <Object?>[];
    await expectLater(
      withTenantTransactionOn(factory, 't1', (tx) async {
        final ex = tx.executor;
        await Future.wait([
          ex
              .execute('SELECT a')
              .then<Object?>((_) => 'ok', onError: (Object e) => e),
          ex
              .execute('SELECT b')
              .then<Object?>((_) => 'ok', onError: (Object e) => e),
        ]).then(results.addAll);
      }, fuseContext: true),
      throwsA(isA<RlsContextException>()),
    );
    expect(results[0], isA<ArgumentError>());
    expect(results[1], isA<RlsContextException>());
    expect(uow.trips, isEmpty);
  });

  test(
      'a failure of a body statement (index >= 1) does not poison: the next '
      'statement goes out', () async {
    uow.failOn = 'BAD';
    await withTenantTransactionOn(factory, 't1', (tx) async {
      try {
        await tx.executor.execute('SELECT BAD');
      } on PgBatchQueryFailedException {
        // caught
      }
      uow.failOn = null;
      (await tx.executor.execute('SELECT 2')).release();
    }, fuseContext: true);
    expect(uow.trips, [
      [_ctx, 'SELECT BAD'],
      ['SELECT 2'],
      ['COMMIT'],
    ]);
  });

  test('default (no flag): context on its own, as before', () async {
    await withTenantTransactionOn(factory, 't1', (tx) async {
      (await tx.executor.execute('SELECT 1')).release();
    });
    expect(uow.trips, [
      [_ctx],
      ['SELECT 1'],
      ['COMMIT'],
    ]);
  });

  test('unit of work without the capability: context on its own', () async {
    final plain = _PlainUow();
    await withTenantTransactionOn(() => plain, 't1', (tx) async {
      (await tx.executor.execute('SELECT 1')).release();
    }, fuseContext: true);
    expect(plain.executed, [_ctx, 'SELECT 1', 'COMMIT']);
  });
}
