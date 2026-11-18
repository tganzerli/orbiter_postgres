import 'package:slingshot_postgres/slingshot_postgres.dart';

import 'named_sql.dart';

/// SQL-first queries with `@name` placeholders on any PostgreSQL executor.
///
/// Works the same on a pooled connection (`withPostgresConnection`), inside
/// `withTransaction`, and on `RlsTransaction.executor`:
///
/// ```dart
/// final users = await exec.query(
///   'SELECT id, name FROM users WHERE org = @org AND active = @active',
///   User.fromRow,
///   params: {'org': orgId, 'active': true},
/// );
/// ```
///
/// The `@name` rewrite is done once per SQL text and cached (see
/// [NamedSql]). Values are converted as the table on `inferParam` shows; pass a
/// `Param` for an explicit type. A missing value throws [ArgumentError]
/// before anything is sent. The result set is always released, also when
/// the mapper throws. A mapper that wants a map can call `row.toMap()`.
extension SqlFirstQueries on PostgresQueryExecutorContract {
  /// Runs [sql] and maps every row with [map].
  Future<List<T>> query<T>(
    String sql,
    T Function(PostgresResultRow row) map, {
    Map<String, Object?> params = const {},
  }) async {
    final rs = await _run(sql, params);
    try {
      return [for (final row in rs.rows) map(row)];
    } finally {
      rs.release();
    }
  }

  /// Runs [sql] and maps the first row with [map], or returns `null` when
  /// there is no row.
  Future<T?> queryFirst<T>(
    String sql,
    T Function(PostgresResultRow row) map, {
    Map<String, Object?> params = const {},
  }) async {
    final rs = await _run(sql, params);
    try {
      return rs.rowCount == 0 ? null : map(rs.row(0));
    } finally {
      rs.release();
    }
  }

  /// Runs [sql] and returns column 0 of the first row, or `null` when there
  /// is no row. Throws a [TypeError] when the value is not a `T`.
  Future<T?> scalar<T>(
    String sql, {
    Map<String, Object?> params = const {},
  }) async {
    final rs = await _run(sql, params);
    try {
      return rs.rowCount == 0 ? null : rs.row(0)[0] as T?;
    } finally {
      rs.release();
    }
  }

  /// Runs several independent [queries] and maps each one's rows with its
  /// own mapper. Returns one list per query, in order; element `i` holds the
  /// values of `queries[i]`.
  ///
  /// Each list is built by its own [SqlBatchQuery], so it is a `List<T>` at
  /// runtime only when the query was created with an explicit type argument
  /// (`SqlBatchQuery<Grant>(...)`). Inside a `[...]` literal the type is
  /// otherwise inferred as `Object?`: read it back with
  /// `out[1].cast<Grant>()`, not `as List<Grant>` (that throws). For typed
  /// results without either, use [SqlBatch] and [runBatch].
  ///
  /// When the executor supports it ([PostgresBatchExecutor], as
  /// `slingshot_postgres`'s own executor does), the statements go to the
  /// server in ONE round-trip, through the statement cache when it is on.
  /// Otherwise (a wrapping executor that does not forward the capability)
  /// they run one after the other: same results, no round-trip saving.
  ///
  /// The statements must not depend on each other. The first failure throws
  /// (naming that statement) and the rest are not run; a transaction around
  /// the call stays open for its owner to end. Every result set is
  /// released, also when a mapper throws.
  Future<List<List<Object?>>> queryBatch(
      List<SqlBatchQuery<Object?>> queries) async {
    if (queries.isEmpty) return const [];
    return _runQueries(queries);
  }

  /// Runs every query added to [batch] and fills its [SqlBatchResult]s:
  ///
  /// ```dart
  /// final batch = SqlBatch();
  /// final users = batch.add('SELECT id, name FROM users WHERE id = @id',
  ///     User.fromRow, params: {'id': id});
  /// final grants = batch.add('SELECT * FROM grants WHERE user_id = @id',
  ///     Grant.fromRow, params: {'id': id});
  /// await exec.runBatch(batch);
  /// users.rows; // List<User>
  /// ```
  ///
  /// Same round-trip, ordering, failure and release rules as [queryBatch].
  /// The results are filled only when every query and mapper succeeded. A
  /// batch runs once: a second call throws [StateError], also after a
  /// failure. An empty batch sends nothing.
  Future<void> runBatch(SqlBatch batch) async {
    batch._start();
    try {
      final slots = batch._results;
      if (slots.isEmpty) {
        batch._finish(true);
        return;
      }
      final lists = await _runQueries([for (final r in slots) r._query]);
      for (var i = 0; i < slots.length; i++) {
        slots[i]._fill(lists[i]);
      }
      batch._finish(true);
    } catch (_) {
      batch._finish(false);
      rethrow;
    }
  }

  Future<List<List<Object?>>> _runQueries(
      List<SqlBatchQuery<Object?>> queries) async {
    final self = this;
    if (self is! PostgresBatchExecutor) {
      final out = <List<Object?>>[];
      for (final q in queries) {
        final rs = await _run(q.sql, q.params);
        try {
          out.add(q._mapRows(rs.rows));
        } finally {
          rs.release();
        }
      }
      return out;
    }
    final batch = <PgBatchQuery>[];
    for (final q in queries) {
      final named = NamedSql.cached(q.sql);
      batch.add(PgBatchQuery(named.sql, named.bind(q.params)));
    }
    final sets = await (self as PostgresBatchExecutor).executeBatch(batch);
    try {
      return [
        for (var i = 0; i < queries.length; i++)
          queries[i]._mapRows(sets[i].rows)
      ];
    } finally {
      for (final rs in sets) {
        rs.release();
      }
    }
  }

  Future<PostgresResultSet> _run(String sql, Map<String, Object?> params) {
    final named = NamedSql.cached(sql);
    final bound = named.bind(params);
    if (bound.isEmpty) return execute(named.sql);
    return execute(named.sql, params: bound);
  }
}

/// Rewrites [sql] and binds [params] into the positional statement that
/// `PostgresRepository`'s `*SqlParams` hooks return.
SqlStmt namedStmt(String sql, Map<String, Object?> params) {
  final named = NamedSql.cached(sql);
  return (named.sql, named.bind(params));
}

/// One statement of [SqlFirstQueries.queryBatch]: SQL with `@name`
/// placeholders, its values, and the mapper for its rows.
final class SqlBatchQuery<T> {
  const SqlBatchQuery(this.sql, this.map, {this.params = const {}});

  final String sql;
  final T Function(PostgresResultRow row) map;
  final Map<String, Object?> params;

  // Built here, where T is the query's own type argument, so the list is a
  // List<T> at runtime.
  List<T> _mapRows(Iterable<PostgresResultRow> rows) =>
      [for (final row in rows) map(row)];
}

/// Independent queries to run together with [SqlFirstQueries.runBatch],
/// each read back through the typed [SqlBatchResult] that [add] returns.
///
/// A batch runs once; [add] after [SqlFirstQueries.runBatch] started throws
/// [StateError].
final class SqlBatch {
  final List<SqlBatchResult<Object?>> _results = [];
  int _state = 0; // 0 open, 1 running, 2 done, 3 failed

  /// Adds a query with `@name` placeholders and [params], mapped with
  /// [map]; its rows are on the returned result after the batch ran.
  SqlBatchResult<T> add<T>(
    String sql,
    T Function(PostgresResultRow row) map, {
    Map<String, Object?> params = const {},
  }) {
    if (_state != 0) {
      throw StateError('SqlBatch.add after runBatch started');
    }
    final result =
        SqlBatchResult<T>._(SqlBatchQuery<T>(sql, map, params: params));
    _results.add(result);
    return result;
  }

  /// Number of queries added.
  int get length => _results.length;

  void _start() {
    if (_state != 0) {
      throw StateError('SqlBatch already ran; build a new one');
    }
    _state = 1;
  }

  void _finish(bool ok) => _state = ok ? 2 : 3;
}

/// The rows of one query of a [SqlBatch], typed by its mapper.
final class SqlBatchResult<T> {
  SqlBatchResult._(this._query);

  final SqlBatchQuery<T> _query;
  List<T>? _rows;

  /// The mapped rows. Throws [StateError] before the batch ran, or when it
  /// failed.
  List<T> get rows =>
      _rows ??
      (throw StateError(
          'SqlBatchResult.rows read before runBatch completed successfully'));

  void _fill(List<Object?> rows) => _rows = rows as List<T>;
}
