import 'package:slingshot_postgres/slingshot_postgres.dart';

/// One database transaction wrapping a whole test, rolled back at the end.
///
/// The code under test receives [unitOfWork] where it takes a unit-of-work
/// factory (`withTenantTransactionOn`, `rlsTransactionOn`), or `unitOfWork()`
/// where it takes a unit (`withTransactionOn`): each unit is a savepoint of
/// the test transaction, so its `commit` is a `RELEASE SAVEPOINT` and nothing
/// outlives [rollback].
///
/// ```dart
/// final test = await PostgresTestTransaction.open(pool);
/// try {
///   await withTenantTransactionOn(test.unitOfWork, tenantId, createOrder);
///   // test.executor sees what the unit "committed".
/// } finally {
///   await test.rollback();
/// }
/// ```
///
/// Differences from real transactions:
///
/// - settings local to a transaction (`set_config(..., true)`, so the RLS
///   tenant) last until [rollback], not until the unit "commits": this cannot
///   test isolation between transactions of different tenants;
/// - deferred constraints and deferred triggers never run;
/// - `now()` is the same for the whole test;
/// - changing the isolation level (`SET TRANSACTION ISOLATION LEVEL`) fails
///   inside a unit, which is a subtransaction;
/// - the units do not implement `PostgresSavepoints`: code that calls
///   `savepoint` on its unit of work cannot be tested with this;
/// - code that uses the pool directly is outside the test transaction;
/// - one unit at a time: a second `begin` while one is open throws
///   [StateError].
final class PostgresTestTransaction {
  PostgresTestTransaction._(this._outer);

  final UnitOfWork<PostgresQueryExecutorContract> _outer;
  _TestUnitOfWork? _current;
  int _seq = 0;

  /// Takes a connection from [pool] and opens the test transaction. The
  /// `BEGIN` goes with the first statement.
  static Future<PostgresTestTransaction> open(
      PostgresConnectionPool pool) async {
    final outer = PostgresUnitOfWork(pool);
    await outer.begin();
    return PostgresTestTransaction._(outer);
  }

  /// The executor of the test transaction, for arranging and asserting.
  PostgresQueryExecutorContract get executor => _outer.executor;

  /// A new unit of work nested in the test transaction. Pass it as the
  /// factory: `test.unitOfWork`.
  UnitOfWork<PostgresQueryExecutorContract> unitOfWork() =>
      _TestUnitOfWork(this);

  /// Rolls everything back and returns the connection to the pool. Calling it
  /// twice is a no-op.
  Future<void> rollback() => _outer.close();
}

final class _TestUnitOfWork
    implements UnitOfWork<PostgresQueryExecutorContract> {
  _TestUnitOfWork(this._test);

  final PostgresTestTransaction _test;
  String? _savepoint;
  _UnitExecutor? _executor;

  @override
  bool get isActive => _savepoint != null && _test._outer.isActive;

  @override
  PostgresQueryExecutorContract get executor {
    if (!isActive) {
      throw TransactionStateError(
          'No active transaction; call begin() before executor.');
    }
    return _executor!;
  }

  @override
  Future<void> begin() async {
    if (_savepoint != null) {
      throw TransactionStateError(
          'Transaction already active; nested begin() is not supported.');
    }
    if (_test._current != null) {
      throw StateError('PostgresTestTransaction runs one unit at a time');
    }
    _test._current = this;
    final name = 'orbiter_test_sp_${++_test._seq}';
    try {
      await _send('SAVEPOINT $name');
    } catch (_) {
      _test._current = null;
      rethrow;
    }
    _savepoint = name;
    _executor = _UnitExecutor(this);
  }

  /// As a real `COMMIT`: on a transaction aborted by a failed statement it
  /// undoes the unit and returns normally.
  @override
  Future<void> commit() async {
    final name = _end('commit');
    try {
      await _send('RELEASE SAVEPOINT $name');
    } on QueryFailedException {
      await _undo(name);
    }
  }

  @override
  Future<void> rollback() async => _undo(_end('rollback'));

  @override
  Future<void> close() async {
    if (!isActive) return;
    try {
      await _undo(_end('close'));
    } catch (_) {
      // best-effort, as the contract requires
    }
  }

  String _end(String call) {
    final name = _savepoint;
    if (name == null || !_test._outer.isActive) {
      throw TransactionStateError(
          'No active transaction; $call() without begin().');
    }
    _savepoint = null;
    _executor = null;
    _test._current = null;
    return name;
  }

  /// A failure here ends the test transaction: what should have been undone
  /// could otherwise still be seen by the test.
  Future<void> _undo(String name) async {
    try {
      await _send('ROLLBACK TO SAVEPOINT $name; RELEASE SAVEPOINT $name');
    } catch (_) {
      await _test._outer.close();
      rethrow;
    }
  }

  Future<void> _send(String sql) async =>
      (await _test._outer.executor.execute(sql)).release();
}

/// The executor of one unit: refuses statements once the unit has ended.
final class _UnitExecutor
    implements PostgresQueryExecutorContract, PostgresBatchExecutor {
  _UnitExecutor(this._unit);

  final _TestUnitOfWork _unit;

  PostgresQueryExecutorContract get _inner {
    if (!identical(_unit._executor, this) || !_unit.isActive) {
      throw TransactionStateError('The transaction has ended.');
    }
    return _unit._test._outer.executor;
  }

  @override
  Future<PostgresResultSet> execute(
    String sql, {
    List<Param> params = const [],
    bool binaryResult = false,
  }) async =>
      _inner.execute(sql, params: params, binaryResult: binaryResult);

  @override
  Future<List<PostgresResultSet>> executeBatch(
    List<PgBatchQuery> queries, {
    bool binaryResult = false,
  }) async =>
      (_inner as PostgresBatchExecutor)
          .executeBatch(queries, binaryResult: binaryResult);
}
