/// SQL-first queries against PostgreSQL at localhost:5432 (database `teste`,
/// superuser `postgres`; see the README, "Tests"): `@name` placeholders and
/// inferred parameters on a pooled connection, inside `withTransaction` and
/// on `RlsTransaction.executor`.
///
/// Skips when the native library is not built or Postgres is unreachable.
library;

import 'dart:typed_data';

import 'package:orbiter_postgres/orbiter_postgres.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:test/test.dart';

const _connInfo =
    'host=localhost port=5432 dbname=teste user=postgres password=123';

const _table = 'orbiter_sql_first_live';

final class _Row {
  final int id;
  final String name;
  final bool active;
  const _Row(this.id, this.name, this.active);

  static _Row fromRow(PostgresResultRow r) =>
      _Row(r['id']! as int, r['name']! as String, r['active']! as bool);
}

void main() {
  PostgresConnectionPool? pool;
  String? skipReason;

  setUpAll(() async {
    try {
      final p = PostgresConnectionPool(PoolConfig(
        connInfo: _connInfo,
        minSize: 1,
        maxSize: 2,
        acquireTimeout: const Duration(seconds: 5),
      ));
      await p.start();
      pool = p;
      await withPostgresConnection<void>(p, (exec) async {
        (await exec.execute('DROP TABLE IF EXISTS $_table')).release();
        (await exec.execute('''
          CREATE TABLE $_table (
            id int8 PRIMARY KEY,
            org int4 NOT NULL,
            name text NOT NULL,
            active bool NOT NULL,
            ref uuid,
            note text,
            seen timestamptz,
            blob bytea
          )''')).release();
      });
    } on Object catch (e) {
      skipReason =
          'Postgres or native library unavailable ($e) — start PostgreSQL at localhost:5432';
    }
  });

  tearDownAll(() async {
    final p = pool;
    if (p == null) return;
    await withPostgresConnection<void>(p, (exec) async {
      (await exec.execute('DROP TABLE IF EXISTS $_table')).release();
    });
    await p.close();
  });

  Future<T> onPool<T>(Future<T> Function(PostgresQueryExecutorContract) f) =>
      withPostgresConnection(pool!, f);

  group('SQL-first (live)', () {
    setUp(() async {
      if (skipReason != null) return;
      await onPool((exec) async {
        (await exec.execute('TRUNCATE $_table')).release();
      });
    });

    test('insert with inferred types, then query, queryFirst and scalar',
        () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      final seen = DateTime.utc(2026, 11, 9, 12, 30);
      await onPool((exec) async {
        for (final (id, name, active) in [
          (1, 'ana', true),
          (2, 'bia', false),
          (3, 'caio', true),
        ]) {
          await exec.query(
            'INSERT INTO $_table (id, org, name, active, seen, blob) '
            'VALUES (@id, @org, @name, @active, @seen, @blob) RETURNING id',
            (r) => r[0],
            params: {
              'id': id,
              'org': 10, // int8 parameter into an int4 column
              'name': name,
              'active': active,
              'seen': seen,
              'blob': Uint8List.fromList([id]),
            },
          );
        }

        final actives = await exec.query(
          'SELECT id, name, active FROM $_table '
          'WHERE org = @org AND active = @active ORDER BY id',
          _Row.fromRow,
          params: {'org': 10, 'active': true},
        );
        expect(actives.map((r) => r.name), ['ana', 'caio']);

        final first = await exec.queryFirst(
          'SELECT id, name, active FROM $_table WHERE id = @id',
          _Row.fromRow,
          params: {'id': 2},
        );
        expect(first?.name, 'bia');
        expect(first?.active, isFalse);

        expect(
          await exec.queryFirst(
              'SELECT id, name, active FROM $_table WHERE id = @id',
              _Row.fromRow,
              params: {'id': 99}),
          isNull,
        );

        expect(
          await exec.scalar<int>(
              'SELECT count(*) FROM $_table WHERE org = @org',
              params: {'org': 10}),
          3,
        );
        expect(
          await exec.scalar<DateTime>('SELECT seen FROM $_table WHERE id = @id',
              params: {'id': 1}),
          seen,
        );
      });
    });

    test('a repeated name binds once and is read at every use', () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      await onPool((exec) async {
        expect(
          await exec
              .scalar<int>('SELECT @n::int8 + @n::int8 * 10', params: {'n': 3}),
          33,
        );
      });
    });

    test('null travels with OID 0 and the server infers its type', () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      await onPool((exec) async {
        await exec.query(
          'INSERT INTO $_table (id, org, name, active, note) '
          'VALUES (@id, 1, @name, true, @note) RETURNING id',
          (r) => r[0],
          params: {'id': 50, 'name': 'nulo', 'note': null},
        );
        expect(
          await exec.scalar<int>(
            'SELECT id FROM $_table WHERE note IS NOT DISTINCT FROM @note',
            params: {'note': null},
          ),
          50,
        );
      });
    });

    test('a null with no context needs a cast', () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      await expectLater(
        onPool((exec) =>
            exec.scalar<bool>('SELECT @x IS NULL', params: {'x': null})),
        throwsA(isA<QueryFailedException>()),
      );
      await onPool((exec) async {
        expect(
          await exec
              .scalar<bool>('SELECT @x::int8 IS NULL', params: {'x': null}),
          isTrue,
        );
      });
    });

    test('uuid column: a String needs a cast or an explicit Param', () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      const ref = '00000000-0000-0000-0000-0000000000aa';
      await onPool((exec) async {
        await exec.query(
          'INSERT INTO $_table (id, org, name, active, ref) '
          'VALUES (@id, 1, @name, true, @ref::uuid) RETURNING id',
          (r) => r[0],
          params: {'id': 60, 'name': 'cast', 'ref': ref},
        );
        expect(
          await exec.scalar<int>('SELECT id FROM $_table WHERE ref = @ref',
              params: {'ref': const Param.uuid(ref)}),
          60,
        );
      });
      // Without a cast, text against uuid is refused by the server.
      await expectLater(
        onPool((exec) => exec.scalar<int>(
            'SELECT id FROM $_table WHERE ref = @ref',
            params: {'ref': ref})),
        throwsA(isA<QueryFailedException>()),
      );
    });

    test('a list binds as an array for = ANY', () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      const refs = [
        '00000000-0000-0000-0000-0000000000b1',
        '00000000-0000-0000-0000-0000000000b2',
      ];
      await onPool((exec) async {
        for (final (id, ref) in [(71, refs[0]), (72, refs[1]), (73, null)]) {
          await exec.query(
            'INSERT INTO $_table (id, org, name, active, ref) '
            'VALUES (@id, 1, @name, true, @ref::uuid) RETURNING id',
            (r) => r[0],
            params: {'id': id, 'name': 'arr$id', 'ref': ref},
          );
        }
        final byId = await exec.query(
          'SELECT id FROM $_table WHERE id = ANY(@ids) ORDER BY id',
          (r) => r['id']! as int,
          params: {
            'ids': [73, 71, 999, null],
          },
        );
        expect(byId, [71, 73]);
        // A list of uuid strings is text[]: cast, as for a single uuid.
        final byRef = await exec.query(
          'SELECT id FROM $_table WHERE ref = ANY(@refs::uuid[]) ORDER BY id',
          (r) => r['id']! as int,
          params: {'refs': refs},
        );
        expect(byRef, [71, 72]);
        expect(
          await exec.scalar<int>(
              'SELECT count(*)::int4 FROM $_table WHERE id = ANY(@ids)',
              params: {'ids': <int>[]}),
          0,
        );
      });
    });

    test('inside withTransaction: committed and rolled back', () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      await withTransaction<void>(pool!, (exec) async {
        await exec.query(
          'INSERT INTO $_table (id, org, name, active) '
          'VALUES (@id, 1, @name, true) RETURNING id',
          (r) => r[0],
          params: {'id': 70, 'name': 'tx'},
        );
      });
      await expectLater(
        withTransaction<void>(pool!, (exec) async {
          await exec.query(
            'INSERT INTO $_table (id, org, name, active) '
            'VALUES (@id, 1, @name, true) RETURNING id',
            (r) => r[0],
            params: {'id': 71, 'name': 'rolled back'},
          );
          throw StateError('abort');
        }),
        throwsStateError,
      );
      await onPool((exec) async {
        expect(
          await exec.query(
              'SELECT id FROM $_table WHERE id IN (@a, @b)', (r) => r[0],
              params: {'a': 70, 'b': 71}),
          [70],
        );
      });
    });

    test(
        'queryBatch: one round-trip on the real executor, same results '
        'through a wrapper', () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      final batch = [
        SqlBatchQuery('SELECT @a::int + 1 AS v', (r) => r[0] as int,
            params: {'a': 41}),
        SqlBatchQuery(
            "SELECT current_setting('app.tenant_id', true) || @s AS v",
            (r) => r[0] as String,
            params: {'s': '!'}),
      ];
      final direct = await withTenantTransaction(pool!, 'tenant-b', (tx) {
        expect(tx.executor, isA<PostgresBatchExecutor>());
        return tx.executor.queryBatch(batch);
      });
      expect(direct, [
        [42],
        ['tenant-b!']
      ]);
      // A wrapping executor that does not implement PostgresBatchExecutor:
      // the statements run one by one, with the same results.
      final wrapped = await withTenantTransaction(
          pool!, 'tenant-b', (tx) => _Wrapper(tx.executor).queryBatch(batch));
      expect(wrapped, direct);
    });

    test('runBatch: typed results on the real executor and through a wrapper',
        () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      Future<(List<int>, List<String>)> run(
          PostgresQueryExecutorContract exec) async {
        final batch = SqlBatch();
        final n = batch.add('SELECT @a::int + 1 AS v', (r) => r[0] as int,
            params: {'a': 41});
        final s = batch.add(
            "SELECT current_setting('app.tenant_id', true) || @s AS v",
            (r) => r[0] as String,
            params: {'s': '!'});
        await exec.runBatch(batch);
        return (n.rows, s.rows);
      }

      final direct = await withTenantTransaction(
          pool!, 'tenant-b', (tx) => run(tx.executor));
      expect(direct.$1, [42]);
      expect(direct.$2, ['tenant-b!']);
      final wrapped = await withTenantTransaction(
          pool!, 'tenant-b', (tx) => run(_Wrapper(tx.executor)));
      expect(wrapped.$1, direct.$1);
      expect(wrapped.$2, direct.$2);
    });

    test('on RlsTransaction.executor, with the tenant setting visible',
        () async {
      if (skipReason != null) return markTestSkipped(skipReason!);
      final seen = await withTenantTransaction(pool!, 'tenant-x', (tx) {
        return tx.executor.scalar<String>(
          "SELECT current_setting('app.tenant_id', true) || @suffix",
          params: {'suffix': '!'},
        );
      });
      expect(seen, 'tenant-x!');
    });
  });
}

/// A wrapper over an executor that forwards only the contract, as a consumer's
/// decorator would.
final class _Wrapper implements PostgresQueryExecutorContract {
  _Wrapper(this._inner);
  final PostgresQueryExecutorContract _inner;

  @override
  Future<PostgresResultSet> execute(String sql,
          {List<Param> params = const [], bool binaryResult = false}) =>
      _inner.execute(sql, params: params, binaryResult: binaryResult);
}
