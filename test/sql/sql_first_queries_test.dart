import 'package:orbiter_postgres/orbiter_postgres.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:test/test.dart';

final class _FakeRow implements PostgresResultRow {
  final List<Object?> values;
  _FakeRow(this.values);

  @override
  Object? operator [](Object key) => values[key as int];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FakeResultSet implements PostgresResultSet {
  final List<List<Object?>> data;
  int releases = 0;
  _FakeResultSet(this.data);

  @override
  int get rowCount => data.length;

  @override
  PostgresResultRow row(int i) => _FakeRow(data[i]);

  @override
  Iterable<PostgresResultRow> get rows => data.map(_FakeRow.new);

  @override
  void release() => releases++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FakeExec implements PostgresQueryExecutorContract {
  final List<List<Object?>> rows;
  final sql = <String>[];
  final params = <List<Param>?>[];
  final sets = <_FakeResultSet>[];
  _FakeExec([this.rows = const []]);

  @override
  Future<PostgresResultSet> execute(
    String sql, {
    List<Param>? params,
    bool binaryResult = false,
  }) async {
    this.sql.add(sql);
    this.params.add(params);
    final rs = _FakeResultSet(rows);
    sets.add(rs);
    return rs;
  }
}

/// An executor with the batch capability: records what [executeBatch] got
/// and answers each statement with the next canned rows.
final class _FakeBatchExec extends _FakeExec implements PostgresBatchExecutor {
  final List<List<List<Object?>>> answers;
  final batches = <List<PgBatchQuery>>[];
  _FakeBatchExec(this.answers);

  @override
  Future<List<PostgresResultSet>> executeBatch(List<PgBatchQuery> queries,
      {bool binaryResult = false}) async {
    batches.add(queries);
    final out = <PostgresResultSet>[];
    for (var i = 0; i < queries.length; i++) {
      final rs = _FakeResultSet(answers[i]);
      sets.add(rs);
      out.add(rs);
    }
    return out;
  }
}

void main() {
  setUp(NamedSql.clearCache);

  group('queryBatch', () {
    test('uses executeBatch when the executor supports it', () async {
      final exec = _FakeBatchExec([
        [
          [1]
        ],
        [
          ['a'],
          ['b']
        ],
      ]);
      final out = await exec.queryBatch([
        SqlBatchQuery('SELECT n FROM t WHERE id = @id', (r) => r[0] as int,
            params: {'id': 5}),
        SqlBatchQuery('SELECT s FROM u WHERE org = @org AND k = @k',
            (r) => r[0] as String,
            params: {'k': 'x', 'org': 2}),
      ]);
      expect(out, [
        [1],
        ['a', 'b']
      ]);
      // The read-back the dartdoc and the README show.
      final strings = out[1].cast<String>();
      expect(strings, ['a', 'b']);
      expect(() => out[1] as List<String>, throwsA(isA<TypeError>()),
          reason: 'the lists are List<Object?>; `as` is the wrong read-back');
      expect(exec.sql, isEmpty, reason: 'no one-by-one execute');
      final sent = exec.batches.single;
      expect(sent.map((q) => q.sql), [
        r'SELECT n FROM t WHERE id = $1',
        r'SELECT s FROM u WHERE org = $1 AND k = $2',
      ]);
      expect(sent[1].params.map((p) => p.oid),
          [Param.int8(2).oid, const Param.text('x').oid]);
      expect(exec.sets.every((rs) => rs.releases == 1), isTrue);
    });

    test('runs one after the other without the capability', () async {
      final exec = _FakeExec([
        [9]
      ]);
      final out = await exec.queryBatch([
        SqlBatchQuery('SELECT 1 WHERE @a', (r) => r[0], params: {'a': true}),
        SqlBatchQuery('SELECT 2', (r) => r[0]),
      ]);
      expect(out, [
        [9],
        [9]
      ]);
      expect(exec.sql, [r'SELECT 1 WHERE $1', 'SELECT 2']);
      expect(exec.sets.every((rs) => rs.releases == 1), isTrue);
    });

    test('releases every set when a mapper throws', () async {
      final exec = _FakeBatchExec([
        [
          [1]
        ],
        [
          [2]
        ],
      ]);
      await expectLater(
          exec.queryBatch([
            SqlBatchQuery('SELECT 1', (r) => r[0]),
            SqlBatchQuery('SELECT 2', (r) => throw StateError('boom')),
          ]),
          throwsStateError);
      expect(exec.sets.every((rs) => rs.releases == 1), isTrue);
    });

    test('an empty list sends nothing', () async {
      final exec = _FakeBatchExec(const []);
      expect(await exec.queryBatch(const []), isEmpty);
      expect(exec.batches, isEmpty);
    });

    test('an explicit type argument gives a List<T> at runtime', () async {
      final exec = _FakeBatchExec([
        [
          ['a'],
          ['b']
        ],
      ]);
      final out = await exec.queryBatch([
        SqlBatchQuery<String>('SELECT s FROM u', (r) => r[0] as String),
      ]);
      expect(out[0] as List<String>, ['a', 'b']);
    });
  });

  group('runBatch', () {
    test('one executeBatch, typed results, every set released', () async {
      final exec = _FakeBatchExec([
        [
          [1]
        ],
        [
          ['a'],
          ['b']
        ],
      ]);
      final batch = SqlBatch();
      final ints = batch.add(
          'SELECT n FROM t WHERE id = @id', (r) => r[0] as int,
          params: {'id': 5});
      final strings = batch.add('SELECT s FROM u', (r) => r[0] as String);
      expect(batch.length, 2);
      await exec.runBatch(batch);
      final List<int> i = ints.rows;
      final List<String> s = strings.rows;
      expect(i, [1]);
      expect(s, ['a', 'b']);
      expect(ints.rows, isA<List<int>>());
      expect(strings.rows, isA<List<String>>());
      expect(exec.sql, isEmpty, reason: 'no one-by-one execute');
      expect(exec.batches.single.map((q) => q.sql),
          [r'SELECT n FROM t WHERE id = $1', 'SELECT s FROM u']);
      expect(exec.sets.every((rs) => rs.releases == 1), isTrue);
    });

    test('typed results also without the capability', () async {
      final exec = _FakeExec([
        [9]
      ]);
      final batch = SqlBatch();
      final a = batch
          .add('SELECT 1 WHERE @a', (r) => r[0] as int, params: {'a': true});
      final b = batch.add('SELECT 2', (r) => '${r[0]}');
      await exec.runBatch(batch);
      expect(a.rows, isA<List<int>>());
      expect(b.rows, isA<List<String>>());
      expect(b.rows, ['9']);
      expect(exec.sql, [r'SELECT 1 WHERE $1', 'SELECT 2']);
      expect(exec.sets.every((rs) => rs.releases == 1), isTrue);
    });

    test('a mapper that throws releases every set and fills nothing', () async {
      final exec = _FakeBatchExec([
        [
          [1]
        ],
        [
          [2]
        ],
      ]);
      final batch = SqlBatch();
      final ok = batch.add('SELECT 1', (r) => r[0]);
      batch.add<Object?>('SELECT 2', (r) => throw StateError('boom'));
      await expectLater(exec.runBatch(batch), throwsStateError);
      expect(exec.sets.every((rs) => rs.releases == 1), isTrue);
      expect(() => ok.rows, throwsStateError,
          reason: 'a failed batch leaves no half-filled results');
      expect(() => exec.runBatch(batch), throwsStateError,
          reason: 'a batch runs once, also after a failure');
    });

    test('rows before running, a second run and add after run throw', () async {
      final exec = _FakeBatchExec([
        [
          [1]
        ],
      ]);
      final batch = SqlBatch();
      final r = batch.add('SELECT 1', (row) => row[0] as int);
      expect(() => r.rows, throwsStateError);
      await exec.runBatch(batch);
      expect(r.rows, [1]);
      await expectLater(exec.runBatch(batch), throwsStateError);
      expect(() => batch.add('SELECT 2', (row) => row[0]), throwsStateError);
      expect(exec.batches, hasLength(1));
    });

    test('an empty batch sends nothing', () async {
      final exec = _FakeBatchExec(const []);
      await exec.runBatch(SqlBatch());
      expect(exec.batches, isEmpty);
      expect(exec.sql, isEmpty);
    });
  });

  group('query', () {
    test('rewrites, binds in order, maps every row and releases', () async {
      final exec = _FakeExec([
        [1, 'a'],
        [2, 'b'],
      ]);
      final out = await exec.query(
        'SELECT id, name FROM t WHERE org = @org AND active = @active',
        (r) => '${r[0]}:${r[1]}',
        params: {'active': true, 'org': 7},
      );
      expect(out, ['1:a', '2:b']);
      expect(exec.sql.single,
          r'SELECT id, name FROM t WHERE org = $1 AND active = $2');
      final bound = exec.params.single!;
      expect(bound.map((p) => p.oid),
          [Param.int8(7).oid, const Param.bool(true).oid]);
      expect(exec.sets.single.releases, 1);
    });

    test('without placeholders and params uses the simple path', () async {
      final exec = _FakeExec([
        [1],
      ]);
      await exec.query('SELECT 1', (r) => r[0]);
      expect(exec.sql.single, 'SELECT 1');
      expect(exec.params.single, isNull);
    });

    test('releases the result set when the mapper throws', () async {
      final exec = _FakeExec([
        [1],
      ]);
      await expectLater(
        exec.query<int>('SELECT @x', (r) => throw StateError('boom'),
            params: {'x': 1}),
        throwsStateError,
      );
      expect(exec.sets.single.releases, 1);
    });

    test('a missing value throws before anything is sent', () async {
      final exec = _FakeExec();
      await expectLater(
        exec.query('SELECT @a, @b', (r) => r, params: {'a': 1}),
        throwsArgumentError,
      );
      expect(exec.sql, isEmpty);
    });
  });

  group('queryFirst', () {
    test('maps only the first row', () async {
      final exec = _FakeExec([
        ['first'],
        ['second'],
      ]);
      expect(await exec.queryFirst('SELECT n FROM t', (r) => r[0]), 'first');
      expect(exec.sets.single.releases, 1);
    });

    test('returns null on no rows and still releases', () async {
      final exec = _FakeExec();
      expect(
        await exec.queryFirst('SELECT n FROM t WHERE id = @id', (r) => r[0],
            params: {'id': 1}),
        isNull,
      );
      expect(exec.sets.single.releases, 1);
    });
  });

  group('scalar', () {
    test('returns column 0 of row 0', () async {
      final exec = _FakeExec([
        [42, 'ignored'],
      ]);
      expect(await exec.scalar<int>('SELECT count(*), 1 FROM t'), 42);
      expect(exec.sets.single.releases, 1);
    });

    test('null when there is no row', () async {
      expect(await _FakeExec().scalar<int>('SELECT 1 WHERE false'), isNull);
    });

    test('wrong type throws TypeError and still releases', () async {
      final exec = _FakeExec([
        ['text'],
      ]);
      await expectLater(
          exec.scalar<int>('SELECT 1'), throwsA(isA<TypeError>()));
      expect(exec.sets.single.releases, 1);
    });
  });

  test('namedStmt returns the positional record', () {
    final (sql, params) = namedStmt('DELETE FROM t WHERE id = @id', {'id': 3});
    expect(sql, r'DELETE FROM t WHERE id = $1');
    expect(params.single.oid, Param.int8(3).oid);
  });

  test('the rewrite is cached across calls', () async {
    final exec = _FakeExec();
    await exec.query('SELECT @x', (r) => r, params: {'x': 1});
    await exec.query('SELECT @x', (r) => r, params: {'x': 2});
    expect(NamedSql.cacheSize, 1);
  });
}
