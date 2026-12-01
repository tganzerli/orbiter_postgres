import 'dart:async';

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

  /// The context statement still to be sent, in the fused mode of
  /// `withTenantTransaction(fuseContext: true)`: it rides the first statement
  /// that goes to the database. `null` once sent, and in the default mode.
  PgBatchQuery? _pendingContext;

  /// Set when the context statement failed in the fused mode: the
  /// transaction can no longer commit, whatever the body does after.
  RlsContextException? _contextFailure;

  _FusedContextExecutor? _fused;

  /// While the first send of the fused mode is in flight: a concurrent call
  /// waits for it, so it never goes out before the context is confirmed.
  Future<void>? _contextInFlight;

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
  ///
  /// In the fused mode (`withTenantTransaction(fuseContext: true)`) the
  /// first statement sent through it carries the tenant context ahead of it,
  /// in the same round-trip; a failure of the context is an
  /// [RlsContextException] thrown by that first call.
  PostgresQueryExecutorContract get executor {
    if (_pendingContext == null && _contextFailure == null) {
      return _uow.executor;
    }
    return _fused ??= _FusedContextExecutor(this, _uow.executor);
  }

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
  /// results. In the fused mode, as the first statement of the transaction,
  /// the tenant context rides the same round-trip
  /// ([PostgresCommitWithLeading], `slingshot_postgres` 0.1.16), and a
  /// failure of the context is an [RlsContextException].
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
    final inFlight = _contextInFlight;
    if (inFlight != null) await inFlight;
    final failed = _contextFailure;
    if (failed != null) throw failed;
    final uow = _uow;
    final PostgresResultSet rs;
    final context = _takePendingContext();
    try {
      if (context != null) {
        // Fused mode, nothing sent yet: context, statement and COMMIT in one
        // round-trip. A context failure is the context's, not the
        // statement's; the unit of work is already rolled back and closed.
        try {
          rs = await (uow as PostgresCommitWithLeading).commitWithLeading(
              [context], PgBatchQuery(sql, params),
              binaryResult: binaryResult);
        } on PgBatchQueryFailedException catch (error, stackTrace) {
          if (error.index == 0) throw _failContext(error, stackTrace);
          Error.throwWithStackTrace(
              PgBatchQueryFailedException(0, error.sql, error.serverMessage,
                  code: error.code),
              stackTrace);
        }
      } else if (uow is PostgresCommitWith) {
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
  PgBatchQuery _contextQuery() {
    final sql = StringBuffer(r'SELECT set_config($1, $2, true)');
    final params = [Param.text(settingName), Param.text(tenantId)];
    for (final MapEntry(:key, :value) in _localSettings.entries) {
      final n = params.length;
      sql.write(', set_config(\$${n + 1}, \$${n + 2}, true)');
      params
        ..add(Param.text(key))
        ..add(Param.text(value));
    }
    return PgBatchQuery(sql.toString(), params);
  }

  /// Sends the context statement on its own: the default mode, and the
  /// fused mode's fallback. Its failure propagates as is; the caller maps
  /// it to [RlsContextException].
  @internal
  Future<void> applyContext() async {
    final q = _contextQuery();
    final rs = await _uow.executor.execute(q.sql, params: q.params);
    rs.release();
  }

  /// Fused mode: keeps the context statement to send with the first
  /// statement of the body (or with the `COMMIT`), instead of on its own.
  /// Returns `false`, deferring nothing, when the unit of work cannot send
  /// it in one round-trip with what follows (no [PostgresBatchExecutor]
  /// executor or no [PostgresCommitWithLeading]); the caller then uses
  /// [applyContext].
  @internal
  bool deferContext() {
    if (_uow is! PostgresCommitWithLeading) return false;
    if (_uow.executor is! PostgresBatchExecutor) return false;
    _pendingContext = _contextQuery();
    return true;
  }

  /// The failure of the context statement in the fused mode, if any.
  @internal
  RlsContextException? get contextFailure => _contextFailure;

  PgBatchQuery? _takePendingContext() {
    final q = _pendingContext;
    _pendingContext = null;
    return q;
  }

  RlsContextException _failContext(Object error, StackTrace stackTrace) =>
      _contextFailure = RlsContextException(tenantId, error, stackTrace);

  /// `COMMIT`. In the fused mode with nothing sent yet, the context
  /// statement goes with it, in one round-trip, so a bad context is still
  /// reported ([RlsContextException]) and not committed past.
  @internal
  Future<void> commit() async {
    final context = _takePendingContext();
    if (context == null) return _uow.commit();
    try {
      (await (_uow as PostgresCommitWithLeading)
              .commitWithLeading(const [], context))
          .release();
    } on PgBatchQueryFailedException catch (error, stackTrace) {
      throw _failContext(error, stackTrace);
    }
  }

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

/// The executor of a fused-mode transaction: the first statement it sends
/// carries the pending context statement ahead of it, in one batch (one
/// round-trip, the deferred `BEGIN` included); after that it forwards.
/// Implements [PostgresBatchExecutor] so helpers that batch keep the saving.
final class _FusedContextExecutor
    implements PostgresQueryExecutorContract, PostgresBatchExecutor {
  _FusedContextExecutor(this._tx, this._inner);

  final RlsTransaction _tx;
  final PostgresQueryExecutorContract _inner;

  @override
  Future<PostgresResultSet> execute(
    String sql, {
    List<Param> params = const [],
    bool binaryResult = false,
  }) async {
    // Only when a first send is in flight: `await null` would yield and let
    // a concurrent call pass this check before the first send is marked.
    final inFlight = _tx._contextInFlight;
    if (inFlight != null) await inFlight;
    final failed = _tx._contextFailure;
    if (failed != null) throw failed;
    final context = _tx._takePendingContext();
    if (context == null) {
      return _inner.execute(sql, params: params, binaryResult: binaryResult);
    }
    final sets =
        await _batch(context, [PgBatchQuery(sql, params)], binaryResult);
    return sets.single;
  }

  @override
  Future<List<PostgresResultSet>> executeBatch(
    List<PgBatchQuery> queries, {
    bool binaryResult = false,
  }) async {
    // Only when a first send is in flight: `await null` would yield and let
    // a concurrent call pass this check before the first send is marked.
    final inFlight = _tx._contextInFlight;
    if (inFlight != null) await inFlight;
    final failed = _tx._contextFailure;
    if (failed != null) throw failed;
    final context = _tx._takePendingContext();
    if (context == null) {
      return (_inner as PostgresBatchExecutor)
          .executeBatch(queries, binaryResult: binaryResult);
    }
    return _batch(context, queries, binaryResult);
  }

  /// `[context, ...queries]` in one batch. Returns the result sets of
  /// [queries]; a failure of the context is an [RlsContextException], a
  /// failure of `queries[i]` is reported with `index` `i`, as the caller
  /// numbered it.
  Future<List<PostgresResultSet>> _batch(PgBatchQuery context,
      List<PgBatchQuery> queries, bool binaryResult) async {
    final inFlight = Completer<void>();
    _tx._contextInFlight = inFlight.future;
    final List<PostgresResultSet> sets;
    try {
      sets = await (_inner as PostgresBatchExecutor)
          .executeBatch([context, ...queries], binaryResult: binaryResult);
    } on PgBatchQueryFailedException catch (error, stackTrace) {
      if (error.index == 0) throw _tx._failContext(error, stackTrace);
      // The context ran; a statement of the body failed.
      Error.throwWithStackTrace(
          PgBatchQueryFailedException(
              error.index - 1, error.sql, error.serverMessage,
              code: error.code),
          stackTrace);
    } on Object catch (error, stackTrace) {
      // Not sent (a malformed parameter, a refused dispatch) or sent with an
      // unknown outcome (a timeout, a lost connection): the context cannot be
      // taken as applied, and the deferred BEGIN may be gone with it. Nothing
      // else may go through this transaction, and it may not commit: the
      // failure is recorded as the context's. The caller gets the original
      // error now; every later use, and withTenantTransaction at the end,
      // gets the RlsContextException.
      _tx._failContext(error, stackTrace);
      rethrow;
    } finally {
      _tx._contextInFlight = null;
      inFlight.complete();
    }
    sets.first.release();
    return sets.sublist(1);
  }
}
