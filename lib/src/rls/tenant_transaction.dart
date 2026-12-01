import 'package:slingshot_postgres/slingshot_postgres.dart';

import 'rls_exceptions.dart';
import 'rls_transaction.dart';

/// Runs [body] inside one RLS transaction opened by the caller (a repository
/// or a use case), not by the request pipeline.
///
/// Same sequence as `rlsTransaction`, without the `Request` around it:
///
/// - `null` or empty [tenantId] throws [TenantRequiredException], and an
///   invalid [localSettings] name throws [ArgumentError], both before the pool
///   is touched;
/// - `BEGIN`; a [PoolExhaustedException] propagates, for the caller to map
///   (for example to 503);
/// - the tenant and [localSettings] are applied in one first statement, every
///   name and value bound as a parameter; on failure, rollback and
///   [RlsContextException];
/// - [body] throws: rollback, and the error is rethrown;
/// - [RlsTransaction.setRollbackOnly] was called: rollback, and the value of
///   [body] is returned;
/// - [RlsTransaction.executeAndCommit] committed: nothing more is sent, and
///   the value of [body] is returned;
/// - an `executeAndCommit` failed and [body] caught the error: nothing was
///   committed, and the value of [body] is returned;
/// - otherwise `COMMIT`; on failure, rollback and [RlsCommitException] with
///   `afterResponse: false`.
///
/// The connection goes back to the pool on every exit.
///
/// **[fuseContext]** (default `false`): the tenant and [localSettings]
/// statement is not sent on its own but with the first statement [body]
/// sends through `tx.executor` (an `execute`, an `executeBatch` or
/// [RlsTransaction.executeAndCommit]), in one batch: one round-trip less per
/// transaction. It is still the first statement of the transaction, bound
/// and transaction-local, and if it fails the server skips what came with
/// it. What changes is where the failure shows: the [RlsContextException]
/// is thrown by that first call inside [body], not before [body] runs. It is
/// rethrown by this function even if [body] catches it, and nothing is
/// committed. A first call that fails for another reason (a malformed
/// parameter, a refused or lost connection) leaves the context unconfirmed:
/// it throws its own error, and every later call, and this function at the
/// end, throw [RlsContextException], sending nothing more; that includes an
/// error of [body]'s own first statement raised before it is sent, such as a
/// malformed parameter, which then reaches the caller of this function as the
/// cause of the [RlsContextException]. Concurrent calls on `tx.executor`
/// during that first send wait for it. A [body] that sends nothing commits
/// the statement with the `COMMIT`, in one round-trip, so a bad context is
/// still reported. Needs a unit of work with `PostgresCommitWithLeading` and a
/// batching executor
/// (`PostgresUnitOfWork`, `slingshot_postgres` 0.1.16); any other falls back
/// to the statement on its own.
Future<T> withTenantTransaction<T>(
  PostgresConnectionPool pool,
  String? tenantId,
  Future<T> Function(RlsTransaction tx) body, {
  String settingName = 'app.tenant_id',
  Map<String, String> localSettings = const {},
  bool fuseContext = false,
}) =>
    withTenantTransactionOn(
      () => PostgresUnitOfWork(pool),
      tenantId,
      body,
      settingName: settingName,
      localSettings: localSettings,
      fuseContext: fuseContext,
    );

/// Same as [withTenantTransaction], over any unit-of-work factory. Exists so
/// the policy can be exercised without a native library or a database;
/// production code uses [withTenantTransaction].
Future<T> withTenantTransactionOn<T>(
  UnitOfWork<PostgresQueryExecutorContract> Function() unitOfWorkFactory,
  String? tenantId,
  Future<T> Function(RlsTransaction tx) body, {
  String settingName = 'app.tenant_id',
  Map<String, String> localSettings = const {},
  bool fuseContext = false,
}) async {
  if (tenantId == null || tenantId.isEmpty) {
    throw const TenantRequiredException();
  }
  _checkLocalSettings(localSettings, settingName);
  final settings = Map<String, String>.of(localSettings);

  final uow = unitOfWorkFactory();
  await uow.begin();

  final tx = RlsTransaction.internal(
    uow,
    tenantId,
    settingName,
    localSettings: settings,
    fusedCommitAllowed: true,
  );
  if (!(fuseContext && tx.deferContext())) {
    try {
      await tx.applyContext();
    } on Object catch (error, stackTrace) {
      await tx.abort();
      throw RlsContextException(tenantId, error, stackTrace);
    }
  }

  final T result;
  try {
    result = await body(tx);
  } on Object {
    await tx.abort();
    // Fused mode: a failed context is reported as such even if the body
    // turned it into another error.
    final failure = tx.contextFailure;
    if (failure != null) throw failure;
    rethrow;
  }
  // Fused mode: the body caught the context failure and returned. The
  // transaction is aborted on the server; nothing may be committed.
  final failure = tx.contextFailure;
  if (failure != null) {
    await tx.abort();
    throw failure;
  }

  // executeAndCommit already committed: nothing left to do.
  if (tx.committed) return result;
  // The transaction ended without a commit: an executeAndCommit failed and
  // the function caught the error. Nothing was committed; as with
  // setRollbackOnly, the value is returned.
  if (!tx.isActive) return result;
  if (tx.rollbackOnly) {
    await tx.abort();
    return result;
  }
  try {
    await tx.commit();
  } on RlsContextException {
    // Fused mode, body sent nothing: the context went with the COMMIT and
    // failed; nothing was committed.
    await tx.abort();
    rethrow;
  } catch (error, stackTrace) {
    await tx.abort();
    throw RlsCommitException(
      tenantId,
      error,
      stackTrace,
      afterResponse: false,
    );
  }
  return result;
}

/// Standard settings accepted in `localSettings`, besides prefixed custom
/// ones. A closed list: every one is `USERSET` and none changes the role or
/// what the session can see, and a misspelt name still fails before the pool.
const _standardLocalSettings = {
  'lock_timeout',
  'statement_timeout',
  'idle_in_transaction_session_timeout',
};

/// PostgreSQL only accepts a custom setting with a prefix (`app.x`); the
/// standard ones allowed are [_standardLocalSettings]. Checked here so a bad
/// name fails before a connection is taken, not as an [RlsContextException]
/// inside the transaction.
void _checkLocalSettings(Map<String, String> settings, String settingName) {
  for (final name in settings.keys) {
    if (_standardLocalSettings.contains(name)) continue;
    if (name.isEmpty || !name.contains('.')) {
      throw ArgumentError.value(
        name,
        'localSettings',
        'must be a prefixed custom setting, such as app.correlation_id, or '
            'one of ${_standardLocalSettings.join(', ')}',
      );
    }
    if (name == settingName) {
      throw ArgumentError.value(
        name,
        'localSettings',
        'is the tenant setting; pass the tenant as tenantId',
      );
    }
  }
}
