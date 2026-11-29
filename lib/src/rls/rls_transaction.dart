import 'package:orbiter/orbiter.dart';
import 'package:slingshot_postgres/slingshot_postgres.dart';
import 'package:meta/meta.dart';

import 'rls_exceptions.dart';

/// The transaction bound to one request, with the tenant already applied.
///
/// Handlers reach it through `request.rls`. It exposes the transactional
/// executor only: no pool, no connection and no unit of work, so a handler
/// cannot open an autocommit statement through this package. (A handler that
/// captures the pool by another route is outside what this type can prevent;
/// the README makes that a review rule.)
final class RlsTransaction {
  final UnitOfWork<PostgresQueryExecutorContract> _uow;

  /// Tenant applied to this transaction.
  final String tenantId;

  /// Name of the setting that carries the tenant.
  final String settingName;

  /// Other transaction-local settings applied with the tenant.
  final Map<String, String> _localSettings;

  /// Whether [executeAndCommit] may run: only in `withTenantTransaction`.
  /// The middleware decides the COMMIT from the response status, which a
  /// handler committing early would bypass.
  final bool _fusedCommitAllowed;

  bool _rollbackOnly = false;
  bool _deferredCommit = false;
  bool _committed = false;

  @internal
  RlsTransaction.internal(
    this._uow,
    this.tenantId,
    this.settingName, {
    Map<String, String> localSettings = const {},
    bool fusedCommitAllowed = false,
  })  : _localSettings = localSettings,
        _fusedCommitAllowed = fusedCommitAllowed;

  /// Executor pinned to the transaction. Throws [TransactionStateError] once
  /// the transaction has ended.
  PostgresQueryExecutorContract get executor => _uow.executor;

  /// Whether the transaction is still open.
  bool get isActive => _uow.isActive;

  /// Whether the transaction will be rolled back regardless of the response.
  bool get rollbackOnly => _rollbackOnly;

  /// Forces a rollback for this request, whatever the response status.
  ///
  /// Throws [StateError] after a successful [executeAndCommit]: the
  /// transaction is already committed.
  void setRollbackOnly() {
    if (_committed) {
      throw StateError(
          'setRollbackOnly() after executeAndCommit(): already committed');
    }
    _rollbackOnly = true;
  }

  /// Whether [executeAndCommit] committed the transaction.
  @internal
  bool get committed => _committed;

  /// Runs [sql] and the `COMMIT` in one round-trip and returns the rows of
  /// [sql], which the caller releases. When it returns, the transaction is
  /// committed and ended: the executor is no longer usable, and an error
  /// thrown later by the function passed to `withTenantTransaction`
  /// propagates without undoing the commit.
  ///
  /// The round-trip saving needs a unit of work that implements
  /// [PostgresCommitWith] (`PostgresUnitOfWork` from `slingshot_postgres`
  /// 0.1.15); any other runs `execute` and then `commit`, with the same
  /// results.
  ///
  /// - [sql] fails: its error propagates as is and the transaction is
  ///   rolled back; nothing is committed.
  /// - the `COMMIT` fails: [RlsCommitException] with `afterResponse: false`,
  ///   as when `withTenantTransaction` commits.
  /// - the connection is lost, at any point of the call:
  ///   [RlsCommitException] with `afterResponse: false` and the
  ///   `ConnectionLostException` as cause. With the statement and the
  ///   `COMMIT` in one batch the client cannot tell whether the `COMMIT` ran,
  ///   so both paths report the loss the same way: not committed, or not
  ///   known to be.
  ///
  /// Only available in `withTenantTransaction`: in the `rlsTransaction`
  /// middleware the response status decides the commit, so this throws
  /// [StateError] there. Also [StateError] after [setRollbackOnly].
  Future<PostgresResultSet> executeAndCommit(
    String sql, {
    List<Param> params = const [],
    bool binaryResult = false,
  }) async {
    if (!_fusedCommitAllowed) {
      throw StateError('executeAndCommit() is only available in '
          'withTenantTransaction; in the rlsTransaction middleware the '
          'response status decides the commit');
    }
    if (_rollbackOnly) {
      throw StateError(
          'executeAndCommit() after setRollbackOnly(): would commit a '
          'transaction marked for rollback');
    }
    final uow = _uow;
    final PostgresResultSet rs;
    try {
      if (uow is PostgresCommitWith) {
        rs = await (uow as PostgresCommitWith)
            .commitWith(PgBatchQuery(sql, params), binaryResult: binaryResult);
      } else {
        rs = await _executeThenCommitInSeries(uow, sql, params, binaryResult);
      }
    } on PostgresCommitFailedException catch (error) {
      throw RlsCommitException(
        tenantId,
        error.cause,
        error.causeStackTrace,
        afterResponse: false,
      );
    } on ConnectionLostException catch (error, stackTrace) {
      throw RlsCommitException(tenantId, error, stackTrace,
          afterResponse: false);
    }
    _committed = true;
    return rs;
  }

  /// Fallback of [executeAndCommit] for a unit of work without
  /// [PostgresCommitWith]: two round-trips, the same contract.
  Future<PostgresResultSet> _executeThenCommitInSeries(
    UnitOfWork<PostgresQueryExecutorContract> uow,
    String sql,
    List<Param> params,
    bool binaryResult,
  ) async {
    final PostgresResultSet rs;
    try {
      rs = await uow.executor
          .execute(sql, params: params, binaryResult: binaryResult);
    } on ConnectionLostException catch (error, stackTrace) {
      await uow.close();
      throw RlsCommitException(tenantId, error, stackTrace,
          afterResponse: false);
    } on Object {
      await uow.close();
      rethrow;
    }
    try {
      await uow.commit();
    } catch (error, stackTrace) {
      rs.release();
      await uow.close();
      throw RlsCommitException(tenantId, error, stackTrace,
          afterResponse: false);
    }
    return rs;
  }

  /// `set_config(name, tenant, true)`: transaction-local, both values bound as
  /// parameters (Extended protocol), first statement of the transaction.
  ///
  /// The local settings, when present, go in the same `SELECT`, one
  /// `set_config` each, after the tenant. Without them the statement is the
  /// single-setting one.
  @internal
  Future<void> applyContext() async {
    final sql = StringBuffer(r'SELECT set_config($1, $2, true)');
    final params = [Param.text(settingName), Param.text(tenantId)];
    for (final MapEntry(:key, :value) in _localSettings.entries) {
      final n = params.length;
      sql.write(', set_config(\$${n + 1}, \$${n + 2}, true)');
      params
        ..add(Param.text(key))
        ..add(Param.text(value));
    }
    final rs = await _uow.executor.execute(sql.toString(), params: params);
    rs.release();
  }

  @internal
  Future<void> commit() => _uow.commit();

  /// Best-effort rollback; never throws.
  @internal
  Future<void> abort() => _uow.close();

  /// Streamed bodies: the decision is taken after `next()` and applied by the
  /// cleanup hook, once the body is fully written.
  @internal
  void deferCommit({required bool commit}) {
    _deferredCommit = commit;
  }

  /// Cleanup hook. Idempotent: the buffered path has already ended the
  /// transaction, so this is the safety net and the deferred commit.
  @internal
  Future<void> finish() async {
    if (!_uow.isActive) return;
    if (!_deferredCommit) {
      await _uow.close();
      return;
    }
    try {
      await _uow.commit();
    } catch (error, stackTrace) {
      await _uow.close();
      throw RlsCommitException(
        tenantId,
        error,
        stackTrace,
        afterResponse: true,
      );
    }
  }
}

/// Access to the request's [RlsTransaction].
extension RlsRequest on Request {
  /// The RLS transaction of this request. Throws if the middleware did not run.
  RlsTransaction get rls => context.get<RlsTransaction>();
}
