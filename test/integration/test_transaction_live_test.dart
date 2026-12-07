/// `PostgresTestTransaction` against PostgreSQL at localhost:5432 (database
/// `teste`). Skips when Postgres or the native library is missing.
library;

import 'dart:convert';

import 'package:orbiter/orbiter.dart';
import 'package:orbiter_postgres/orbiter_postgres.dart';
import 'package:orbiter_postgres/testing.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:test/test.dart';

const _conn =
    'host=localhost port=5432 dbname=teste user=postgres password=123';
const _table = 'sp_test_tx';

void main() {
  late PostgresConnectionPool pool;
  var skip = false;

  Future<void> sql(PostgresQueryExecutorContract e, String s) async =>
      (await e.execute(s)).release();

  Future<List<int>> ids(PostgresQueryExecutorContract e) async {
    final rs = await e.execute('SELECT id FROM $_table ORDER BY id');
    final out = [for (final row in rs.rows) row.getInt(0)!];
    rs.release();
    return out;
  }

  setUpAll(() async {
    try {
      pool = PostgresConnectionPool(
          PoolConfig(connInfo: _conn, minSize: 1, maxSize: 2));
      await pool.start();
      await withTransaction(pool, (e) async {
        await sql(e, 'DROP TABLE IF EXISTS $_table');
        await sql(e, 'CREATE TABLE $_table (id int PRIMARY KEY)');
      });
    } catch (_) {
      skip = true;
    }
  });

  tearDownAll(() async {
    if (skip) return;
    await withTransaction(pool, (e) => sql(e, 'DROP TABLE $_table'));
    await pool.close();
  });

  void scenario(
      String name, Future<void> Function(PostgresTestTransaction) body) {
    test(name, () async {
      if (skip) {
        markTestSkipped('native library or Postgres not available');
        return;
      }
      final tx = await PostgresTestTransaction.open(pool);
      try {
        await body(tx);
      } finally {
        await tx.rollback();
      }
      // Nothing outlives the test transaction.
      expect(await withTransaction(pool, ids), isEmpty);
    });
  }

  Future<void> tenant(PostgresTestTransaction tx,
          Future<void> Function(RlsTransaction) body,
          {bool fuse = false}) =>
      withTenantTransactionOn(tx.unitOfWork, 't1', body, fuseContext: fuse);

  Future<void> insert(RlsTransaction rls, int id) =>
      sql(rls.executor, 'INSERT INTO $_table VALUES ($id)');

  scenario('a committed unit is visible, then undone', (tx) async {
    await tenant(tx, (rls) => insert(rls, 1));
    expect(await ids(tx.executor), [1]);
  });

  scenario('a unit that throws is the only thing undone', (tx) async {
    await tenant(tx, (rls) => insert(rls, 1));
    await expectLater(
        tenant(tx, (rls) async {
          await insert(rls, 2);
          await insert(rls, 1); // duplicate key
        }),
        throwsA(isA<QueryFailedException>()));
    expect(await ids(tx.executor), [1]);
  });

  scenario('commit of an aborted unit behaves as the real one', (tx) async {
    Future<void> swallow(RlsTransaction rls) async {
      await insert(rls, 1);
      try {
        await insert(rls, 1);
      } on QueryFailedException {
        // swallowed
      }
    }

    // The real unit of work returns normally and commits nothing.
    await withTenantTransaction(pool, 't1', swallow);
    await tenant(tx, swallow);
    expect(await ids(tx.executor), isEmpty);
  });

  for (final fuse in [false, true]) {
    scenario('executeAndCommit, fuseContext: $fuse', (tx) async {
      await tenant(tx, (rls) async {
        (await rls.executeAndCommit('INSERT INTO $_table VALUES (1)'))
            .release();
      }, fuse: fuse);
      expect(await ids(tx.executor), [1]);
    });
  }

  for (final status in [200, 400]) {
    scenario('middleware answering $status', (tx) async {
      final middleware = rlsTransactionOn(
        unitOfWorkFactory: tx.unitOfWork,
        tenantResolver: (_) => 't1',
        onUnresolved: (_) => Response(401),
      );
      await middleware(
          Request(method: 'POST', uri: Uri.parse('http://localhost/x')),
          (request) async {
        await insert(request.rls, 1);
        return Response(status, body: utf8.encode('{}'));
      });
      expect(await ids(tx.executor), status == 200 ? [1] : isEmpty);
    });
  }

  scenario('one unit at a time, executor dead after the end', (tx) async {
    final first = tx.unitOfWork();
    await first.begin();
    final executor = first.executor;
    await expectLater(tx.unitOfWork().begin(), throwsStateError);
    await first.commit();
    await expectLater(
        executor.execute('SELECT 1'), throwsA(isA<TransactionStateError>()));
    await expectLater(first.rollback(), throwsA(isA<TransactionStateError>()));
  });

  scenario('a failed rollback of a unit ends the test transaction', (tx) async {
    final unit = tx.unitOfWork();
    await unit.begin();
    await sql(unit.executor, 'INSERT INTO $_table VALUES (1)');
    // Takes the savepoint away, so the rollback to it fails.
    await sql(unit.executor, 'RELEASE SAVEPOINT orbiter_test_sp_1');
    await expectLater(unit.rollback(), throwsA(isA<QueryFailedException>()));
    expect(() => tx.executor, throwsA(isA<TransactionStateError>()));
  });

  scenario('executeBatch of a unit, refused after the end', (tx) async {
    final unit = tx.unitOfWork();
    await unit.begin();
    final executor = unit.executor as PostgresBatchExecutor;
    const insertOne = PgBatchQuery('INSERT INTO $_table VALUES (1)');
    for (final rs in await executor.executeBatch([insertOne])) {
      rs.release();
    }
    await unit.commit();
    expect(await ids(tx.executor), [1]);
    await expectLater(executor.executeBatch([insertOne]),
        throwsA(isA<TransactionStateError>()));
  });

  scenario('rollback with a unit open, and twice', (tx) async {
    final unit = tx.unitOfWork();
    await unit.begin();
    await sql(unit.executor, 'INSERT INTO $_table VALUES (1)');
    await tx.rollback();
    await tx.rollback();
    expect(unit.isActive, isFalse);
    await unit.close();
  });

  scenario('middleware whose handler throws', (tx) async {
    final middleware = rlsTransactionOn(
      unitOfWorkFactory: tx.unitOfWork,
      tenantResolver: (_) => 't1',
      onUnresolved: (_) => Response(401),
    );
    await expectLater(
        Future.sync(() => middleware(
                Request(method: 'POST', uri: Uri.parse('http://localhost/x')),
                (request) async {
              await insert(request.rls, 1);
              throw const FormatException('handler');
            })),
        throwsFormatException);
    expect(await ids(tx.executor), isEmpty);
  });
}
