import 'dart:convert';

import 'package:orbiter_postgres/orbiter_postgres.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:test/test.dart';

final class _FakeResultSet implements PostgresResultSet {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _FakeUow
    implements
        UnitOfWork<PostgresQueryExecutorContract>,
        PostgresQueryExecutorContract {
  final calls = <String>[];
  final executed = <String>[];
  final executedParams = <List<Param>>[];
  Object? beginError;
  Object? executeError;
  Object? commitError;

  /// Fails only the statement with this SQL (not the tenant's set_config).
  String? failSql;
  Object? failSqlError;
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
    final error = beginError;
    if (error != null) throw error;
    _active = true;
  }

  @override
  Future<PostgresResultSet> execute(
    String sql, {
    List<Param> params = const [],
    bool binaryResult = false,
  }) async {
    final error = executeError;
    if (error != null) throw error;
    if (sql == failSql) throw failSqlError!;
    executed.add(sql);
    executedParams.add(params);
    return _FakeResultSet();
  }

  @override
  Future<void> commit() async {
    calls.add('commit');
    final error = commitError;
    _active = false;
    if (error != null) throw error;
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

/// A unit of work with the one-round-trip capability, behaving like
/// `PostgresUnitOfWork.commitWith`: the unit ends on every exit.
final class _FusedFakeUow extends _FakeUow implements PostgresCommitWith {
  Object? commitWithError;
  final committedWith = <String>[];

  @override
  Future<PostgresResultSet> commitWith(PgBatchQuery last,
      {bool binaryResult = false}) async {
    if (!_active) throw TransactionStateError('no active transaction');
    calls.add('commitWith');
    _active = false;
    final error = commitWithError;
    if (error != null) throw error;
    committedWith.add(last.sql);
    return _FakeResultSet();
  }
}

List<String> _values(List<Param> params) =>
    [for (final p in params) utf8.decode(p.encode()!)];

void main() {
  late _FakeUow uow;
  late int opened;

  UnitOfWork<PostgresQueryExecutorContract> factory() {
    opened++;
    return uow;
  }

  setUp(() {
    uow = _FakeUow();
    opened = 0;
  });

  group('withTenantTransactionOn', () {
    test('commits and returns the value of the body', () async {
      final result = await withTenantTransactionOn(factory, 't1', (tx) async {
        expect(tx.tenantId, 't1');
        await tx.executor.execute('SELECT 1');
        return 42;
      });
      expect(result, 42);
      expect(uow.calls, ['begin', 'commit']);
      expect(uow.executed.first, r'SELECT set_config($1, $2, true)');
      expect(_values(uow.executedParams.first), ['app.tenant_id', 't1']);
      expect(uow.executed, hasLength(2));
      expect(uow.isActive, isFalse);
    });

    for (final tenant in [null, '']) {
      test('tenant ${tenant ?? 'null'} throws before the pool', () async {
        await expectLater(
          withTenantTransactionOn(factory, tenant, (tx) async => 0),
          throwsA(isA<TenantRequiredException>()),
        );
        expect(opened, 0);
      });
    }

    test('pool exhausted propagates, no statement runs', () async {
      uow.beginError = PoolExhaustedException(const Duration(milliseconds: 5));
      var ran = false;
      await expectLater(
        withTenantTransactionOn(factory, 't1', (tx) async => ran = true),
        throwsA(isA<PoolExhaustedException>()),
      );
      expect(ran, isFalse);
      expect(uow.executed, isEmpty);
    });

    test('body throws: rollback and rethrow', () async {
      final error = StateError('boom');
      await expectLater(
        withTenantTransactionOn(factory, 't1', (tx) async => throw error),
        throwsA(same(error)),
      );
      expect(uow.calls, ['begin', 'close']);
      expect(uow.isActive, isFalse);
    });

    test('setRollbackOnly: rollback and the value is returned', () async {
      final result = await withTenantTransactionOn(factory, 't1', (tx) async {
        tx.setRollbackOnly();
        return 'kept';
      });
      expect(result, 'kept');
      expect(uow.calls, ['begin', 'close']);
      expect(uow.isActive, isFalse);
    });

    test('COMMIT fails: RlsCommitException after rollback', () async {
      uow.commitError = StateError('commit');
      await expectLater(
        withTenantTransactionOn(factory, 't1', (tx) async => 0),
        throwsA(
          isA<RlsCommitException>()
              .having((e) => e.tenantId, 'tenantId', 't1')
              .having((e) => e.afterResponse, 'afterResponse', isFalse)
              .having((e) => e.cause, 'cause', isA<StateError>()),
        ),
      );
      expect(uow.isActive, isFalse);
    });

    test('context fails: RlsContextException, body never runs', () async {
      uow.executeError = StateError('set_config');
      var ran = false;
      await expectLater(
        withTenantTransactionOn(factory, 't1', (tx) async => ran = true),
        throwsA(isA<RlsContextException>()),
      );
      expect(ran, isFalse);
      expect(uow.calls, ['begin', 'close']);
    });

    test('local settings go in the same statement, in order', () async {
      await withTenantTransactionOn(
        factory,
        't1',
        (tx) async => 0,
        settingName: 'app.org',
        localSettings: {'app.correlation_id': 'c-9', 'app.user_id': 'u-3'},
      );
      expect(
        uow.executed.single,
        r'SELECT set_config($1, $2, true), set_config($3, $4, true), '
        r'set_config($5, $6, true)',
      );
      expect(_values(uow.executedParams.single), [
        'app.org',
        't1',
        'app.correlation_id',
        'c-9',
        'app.user_id',
        'u-3',
      ]);
    });

    for (final name in [
      '',
      'correlation_id',
      'app.tenant_id',
      'work_mem',
      'lock_timout',
      'role',
      'search_path',
      'LOCK_TIMEOUT',
    ]) {
      test('local setting "$name" is rejected before the pool', () async {
        await expectLater(
          withTenantTransactionOn(
            factory,
            't1',
            (tx) async => 0,
            localSettings: {name: 'x'},
          ),
          throwsA(isA<ArgumentError>()),
        );
        expect(opened, 0);
      });
    }

    test('an unknown name lists the standard settings in the error', () async {
      await expectLater(
        withTenantTransactionOn(factory, 't1', (tx) async => 0,
            localSettings: {'lock_timout': '1s'}),
        throwsA(isA<ArgumentError>().having((e) => e.message, 'message',
            contains('lock_timeout, statement_timeout'))),
      );
    });

    test('standard settings go in the tenant\'s set_config, as parameters',
        () async {
      await withTenantTransactionOn(
        factory,
        't1',
        (tx) async => 0,
        localSettings: {
          'lock_timeout': '2s',
          'statement_timeout': '5s',
          'idle_in_transaction_session_timeout': '10s',
        },
      );
      expect(
        uow.executed.single,
        r'SELECT set_config($1, $2, true), set_config($3, $4, true), '
        r'set_config($5, $6, true), set_config($7, $8, true)',
      );
      expect(_values(uow.executedParams.single), [
        'app.tenant_id',
        't1',
        'lock_timeout',
        '2s',
        'statement_timeout',
        '5s',
        'idle_in_transaction_session_timeout',
        '10s',
      ]);
      expect(uow.calls, ['begin', 'commit']);
    });
  });

  group('executeAndCommit', () {
    late _FusedFakeUow fused;
    UnitOfWork<PostgresQueryExecutorContract> fusedFactory() => fused;
    setUp(() => fused = _FusedFakeUow());

    const insert = r'INSERT INTO t VALUES ($1) RETURNING id';

    test('1. with PostgresCommitWith: one commitWith, no commit', () async {
      final result =
          await withTenantTransactionOn(fusedFactory, 't1', (tx) async {
        final rs = await tx.executeAndCommit(insert, params: [Param.int4(1)]);
        expect(rs, isA<PostgresResultSet>());
        return 7;
      });
      expect(result, 7);
      expect(fused.calls, ['begin', 'commitWith']);
      expect(fused.committedWith, [insert]);
    });

    test('2. without the capability: execute then commit, once each', () async {
      final result = await withTenantTransactionOn(factory, 't1', (tx) async {
        (await tx.executeAndCommit(insert)).release();
        return 7;
      });
      expect(result, 7);
      expect(uow.calls, ['begin', 'commit']);
      expect(uow.executed.last, insert);
    });

    test('3. COMMIT fails: RlsCommitException with the COMMIT error as cause',
        () async {
      final commitError = QueryFailedException('COMMIT', 'deferred 23505');
      fused.commitWithError =
          PostgresCommitFailedException(commitError, StackTrace.current);
      await expectLater(
        withTenantTransactionOn(
            fusedFactory, 't1', (tx) async => tx.executeAndCommit(insert)),
        throwsA(isA<RlsCommitException>()
            .having((e) => e.afterResponse, 'afterResponse', isFalse)
            .having((e) => e.cause, 'cause', same(commitError))
            .having((e) => e.tenantId, 'tenantId', 't1')),
      );
      expect(fused.calls, ['begin', 'commitWith']);
      expect(fused.isActive, isFalse);
    });

    test('4. statement fails: its own error, unit ended, no commit', () async {
      final error = QueryFailedException(insert, 'division by zero');
      fused.commitWithError = error;
      await expectLater(
        withTenantTransactionOn(
            fusedFactory, 't1', (tx) async => tx.executeAndCommit(insert)),
        throwsA(same(error)),
      );
      expect(fused.calls, ['begin', 'commitWith']);
      expect(fused.isActive, isFalse);
    });

    test('5. connection lost during the batch: RlsCommitException', () async {
      fused.commitWithError = const ConnectionLostException(sql: insert);
      await expectLater(
        withTenantTransactionOn(
            fusedFactory, 't1', (tx) async => tx.executeAndCommit(insert)),
        throwsA(isA<RlsCommitException>()
            .having((e) => e.cause, 'cause', isA<ConnectionLostException>())),
      );
      expect(fused.isActive, isFalse);
    });

    test('5b. fallback, connection lost at the statement: RlsCommitException',
        () async {
      uow
        ..failSql = insert
        ..failSqlError = const ConnectionLostException(sql: insert);
      await expectLater(
        withTenantTransactionOn(
            factory, 't1', (tx) async => tx.executeAndCommit(insert)),
        throwsA(isA<RlsCommitException>()
            .having((e) => e.cause, 'cause', isA<ConnectionLostException>())),
      );
      expect(uow.calls, ['begin', 'close']);
    });

    test('5c. fallback, connection lost at the commit: RlsCommitException',
        () async {
      uow.commitError = const ConnectionLostException(sql: 'COMMIT');
      await expectLater(
        withTenantTransactionOn(
            factory, 't1', (tx) async => tx.executeAndCommit(insert)),
        throwsA(isA<RlsCommitException>()
            .having((e) => e.cause, 'cause', isA<ConnectionLostException>())),
      );
      expect(uow.isActive, isFalse);
    });

    test('6. fallback, commit fails: RlsCommitException, unit closed',
        () async {
      final commitError = QueryFailedException('COMMIT', 'serialization');
      uow.commitError = commitError;
      await expectLater(
        withTenantTransactionOn(
            factory, 't1', (tx) async => tx.executeAndCommit(insert)),
        throwsA(isA<RlsCommitException>()
            .having((e) => e.cause, 'cause', same(commitError))),
      );
      expect(uow.calls, ['begin', 'commit']);
      expect(uow.isActive, isFalse);
    });

    test('7. fallback, statement fails: its own error, no commit', () async {
      final error = QueryFailedException(insert, 'boom');
      uow
        ..failSql = insert
        ..failSqlError = error;
      await expectLater(
        withTenantTransactionOn(
            factory, 't1', (tx) async => tx.executeAndCommit(insert)),
        throwsA(same(error)),
      );
      expect(uow.calls, ['begin', 'close']);
    });

    test('8. after setRollbackOnly: StateError, nothing sent', () async {
      await withTenantTransactionOn(fusedFactory, 't1', (tx) async {
        tx.setRollbackOnly();
        await expectLater(
            tx.executeAndCommit(insert), throwsA(isA<StateError>()));
      });
      expect(fused.calls, ['begin', 'close']);
      expect(fused.committedWith, isEmpty);
    });

    test('9. setRollbackOnly after the commit: StateError', () async {
      await withTenantTransactionOn(fusedFactory, 't1', (tx) async {
        (await tx.executeAndCommit(insert)).release();
        expect(tx.setRollbackOnly, throwsA(isA<StateError>()));
      });
      expect(fused.calls, ['begin', 'commitWith']);
    });

    test(
        '10. second executeAndCommit and executor after: TransactionStateError',
        () async {
      await withTenantTransactionOn(fusedFactory, 't1', (tx) async {
        (await tx.executeAndCommit(insert)).release();
        await expectLater(
            tx.executeAndCommit(insert), throwsA(isA<TransactionStateError>()));
        expect(() => tx.executor, throwsA(isA<TransactionStateError>()));
      });
      expect(fused.calls, ['begin', 'commitWith']);
    });

    test('11. body throws after the commit: propagates, nothing more sent',
        () async {
      final error = StateError('after');
      await expectLater(
        withTenantTransactionOn(fusedFactory, 't1', (tx) async {
          (await tx.executeAndCommit(insert)).release();
          throw error;
        }),
        throwsA(same(error)),
      );
      expect(fused.calls, ['begin', 'commitWith']);
      expect(fused.committedWith, [insert]);
    });

    test('12. body catches the failure: value returned, nothing committed',
        () async {
      fused.commitWithError = QueryFailedException(insert, 'boom');
      final result =
          await withTenantTransactionOn(fusedFactory, 't1', (tx) async {
        try {
          await tx.executeAndCommit(insert);
        } on QueryFailedException {
          return 'handled';
        }
        return 'unreachable';
      });
      expect(result, 'handled');
      expect(fused.calls, ['begin', 'commitWith']);
      expect(fused.committedWith, isEmpty);
    });
  });
}
