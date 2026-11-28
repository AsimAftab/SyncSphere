import 'package:drift/drift.dart';

import 'package:sync_sphere_sdk/src/db/sync_database.dart';
import 'package:sync_sphere_sdk/src/db/tables/mutation_outbox_table.dart';

part 'outbox_dao.g.dart';

@DriftAccessor(tables: <Type>[MutationOutbox])
class OutboxDao extends DatabaseAccessor<SyncDatabase> with _$OutboxDaoMixin {
  OutboxDao(super.db, {Set<String> strictOwnerPrefixes = const <String>{}})
      : _strictOwnerPrefixes = strictOwnerPrefixes;

  /// Optional operation prefixes (e.g. `purchaseInvoice.`) that must never
  /// fall back to legacy null-owner rows when a user is signed in.
  final Set<String> _strictOwnerPrefixes;

  /// FIFO drain query — returns up to [limit] rows that are ready to ship.
  Future<List<OutboxEntry>> nextBatch({
    String? ownerUserId,
    int limit = 20,
    DateTime? now,
  }) {
    final checkedAt = now ?? DateTime.now();
    return (select(mutationOutbox)
          ..where(
            (o) =>
                o.status.equalsValue(OutboxStatus.pending) &
                o.nextAttemptAt.isSmallerOrEqualValue(checkedAt) &
                _ownedBy(o, ownerUserId),
          )
          ..orderBy(<OrderingTerm Function(MutationOutbox)>[
            (o) => OrderingTerm(expression: o.createdAt),
            (o) => OrderingTerm(expression: o.id),
          ])
          ..limit(limit))
        .get();
  }

  Stream<int> watchPendingCount({String? ownerUserId}) {
    return (selectOnly(mutationOutbox)
          ..addColumns(<Expression<Object>>[mutationOutbox.id.count()])
          ..where(
            mutationOutbox.status.equalsValue(OutboxStatus.pending) &
                _ownedBy(mutationOutbox, ownerUserId),
          ))
        .map((row) => row.read(mutationOutbox.id.count()) ?? 0)
        .watchSingle();
  }

  /// How many of this owner's rows are in [status] — e.g. writes that
  /// stopped retrying (`OutboxStatus.deadLetter`).
  Stream<int> watchCountWithStatus(
    OutboxStatus status, {
    String? ownerUserId,
  }) {
    return (selectOnly(mutationOutbox)
          ..addColumns(<Expression<Object>>[mutationOutbox.id.count()])
          ..where(
            mutationOutbox.status.equalsValue(status) &
                _ownedBy(mutationOutbox, ownerUserId),
          ))
        .map((row) => row.read(mutationOutbox.id.count()) ?? 0)
        .watchSingle();
  }

  Future<int> enqueue(MutationOutboxCompanion entry) {
    return into(mutationOutbox).insert(entry);
  }

  Future<bool> markInFlight(
    int id, {
    String? ownerUserId,
    DateTime? claimedAt,
  }) {
    return customUpdate(
      'UPDATE mutation_outbox '
      'SET status = ?, attempts = attempts + 1, in_flight_at = ? '
      'WHERE id = ? AND status = ? '
      'AND (${_ownerSql(ownerUserId)})',
      variables: <Variable<Object>>[
        Variable<String>(OutboxStatus.inFlight.name),
        Variable<DateTime>(claimedAt ?? DateTime.now()),
        Variable<int>(id),
        Variable<String>(OutboxStatus.pending.name),
        if (ownerUserId != null) Variable<String>(ownerUserId),
      ],
      updates: <TableInfo<Table, Object?>>{mutationOutbox},
    ).then((rows) => rows > 0);
  }

  /// Returns claims whose sender may have died after transmission.
  Future<List<OutboxEntry>> expiredClaims({
    required Duration lease,
    String? ownerUserId,
    DateTime? now,
  }) {
    final checkedAt = now ?? DateTime.now();
    final cutoff = checkedAt.subtract(lease);
    return (select(mutationOutbox)
          ..where(
            (o) =>
                o.status.equalsValue(OutboxStatus.inFlight) &
                (o.inFlightAt.isNull() |
                    o.inFlightAt.isSmallerOrEqualValue(cutoff)) &
                _ownedBy(o, ownerUserId),
          ))
        .get();
  }

  /// Requeues one exact expired claim after feature state records that its
  /// server outcome may be unknown.
  Future<bool> requeueExpiredClaim(
    OutboxEntry entry, {
    required DateTime retryAt,
    String? ownerUserId,
  }) {
    final query = update(mutationOutbox)
      ..where(
        (o) =>
            o.id.equals(entry.id) &
            o.status.equalsValue(OutboxStatus.inFlight) &
            (entry.inFlightAt == null
                ? o.inFlightAt.isNull()
                : o.inFlightAt.equals(entry.inFlightAt!)) &
            _ownedBy(o, ownerUserId),
      );
    return query
        .write(
          MutationOutboxCompanion(
            status: const Value<OutboxStatus>(OutboxStatus.pending),
            inFlightAt: const Value<DateTime?>(null),
            nextAttemptAt: Value<DateTime>(retryAt),
          ),
        )
        .then((rows) => rows > 0);
  }

  /// Releases a claim rejected locally as definitely offline or deferred.
  ///
  /// The claim's attempt increment is undone (`MAX(attempts - 1, 0)`) because
  /// no request reached the network.
  Future<bool> releaseUnsentClaim(
    int id, {
    required DateTime claimedAt,
    required DateTime deferUntil,
    String? ownerUserId,
  }) {
    return customUpdate(
      'UPDATE mutation_outbox '
      'SET status = ?, attempts = MAX(attempts - 1, 0), '
      'in_flight_at = NULL, next_attempt_at = ?, last_error = NULL '
      'WHERE id = ? AND status = ? AND in_flight_at = ? '
      'AND (${_ownerSql(ownerUserId)})',
      variables: <Variable<Object>>[
        Variable<String>(OutboxStatus.pending.name),
        Variable<DateTime>(deferUntil),
        Variable<int>(id),
        Variable<String>(OutboxStatus.inFlight.name),
        Variable<DateTime>(claimedAt),
        if (ownerUserId != null) Variable<String>(ownerUserId),
      ],
      updates: <TableInfo<Table, Object?>>{mutationOutbox},
    ).then((rows) => rows > 0);
  }

  /// Cancels queued or dead-lettered mutations for one local entity.
  /// Active `inFlight` rows are never deleted underneath the sender.
  Future<int> deleteCancellableForLocalEntity({
    required String operation,
    required String localEntityId,
    String? ownerUserId,
  }) {
    return (delete(mutationOutbox)
          ..where(
            (o) =>
                o.operation.equals(operation) &
                o.localEntityId.equals(localEntityId) &
                _ownedBy(o, ownerUserId) &
                (o.status.equalsValue(OutboxStatus.pending) |
                    o.status.equalsValue(OutboxStatus.deadLetter)),
          ))
        .go();
  }

  /// Replaces the body of a queued [operation] for [localEntityId] that has
  /// never been sent (`attempts == 0`), and reports whether one was found.
  Future<bool> rewriteUnsentPayload({
    required String operation,
    required String localEntityId,
    required String payloadJson,
    String? ownerUserId,
  }) {
    return (update(mutationOutbox)
          ..where(
            (o) =>
                o.operation.equals(operation) &
                o.localEntityId.equals(localEntityId) &
                o.status.equalsValue(OutboxStatus.pending) &
                o.attempts.equals(0) &
                _ownedBy(o, ownerUserId),
          ))
        .write(MutationOutboxCompanion(payloadJson: Value<String>(payloadJson)))
        .then((rows) => rows > 0);
  }

  /// Active rows (`pending` or `inFlight`) for [operations], oldest first.
  Future<List<OutboxEntry>> activeForOperations(
    List<String> operations, {
    String? ownerUserId,
  }) {
    return (select(mutationOutbox)
          ..where(
            (o) =>
                o.operation.isIn(operations) &
                _ownedBy(o, ownerUserId) &
                (o.status.equalsValue(OutboxStatus.pending) |
                    o.status.equalsValue(OutboxStatus.inFlight)),
          )
          ..orderBy(<OrderingTerm Function(MutationOutbox)>[
            (o) => OrderingTerm(expression: o.createdAt),
            (o) => OrderingTerm(expression: o.id),
          ]))
        .get();
  }

  Future<bool> hasActiveOperationFor({
    required String operation,
    required String localEntityId,
    String? ownerUserId,
  }) async {
    final row = await (selectOnly(mutationOutbox)
          ..addColumns(<Expression<Object>>[mutationOutbox.id])
          ..where(
            mutationOutbox.operation.equals(operation) &
                mutationOutbox.localEntityId.equals(localEntityId) &
                _ownedBy(mutationOutbox, ownerUserId) &
                (mutationOutbox.status.equalsValue(OutboxStatus.pending) |
                    mutationOutbox.status.equalsValue(OutboxStatus.inFlight)),
          )
          ..limit(1))
        .getSingleOrNull();
    return row != null;
  }

  Future<bool> hasActiveForLocalEntity({
    required String localEntityId,
    String? ownerUserId,
  }) async {
    final row = await (selectOnly(mutationOutbox)
          ..addColumns(<Expression<Object>>[mutationOutbox.id])
          ..where(
            mutationOutbox.localEntityId.equals(localEntityId) &
                _ownedBy(mutationOutbox, ownerUserId) &
                (mutationOutbox.status.equalsValue(OutboxStatus.pending) |
                    mutationOutbox.status.equalsValue(OutboxStatus.inFlight)),
          )
          ..limit(1))
        .getSingleOrNull();
    return row != null;
  }

  Future<bool> markSucceeded(int id, {DateTime? claimedAt}) {
    return (update(mutationOutbox)
          ..where(
            (o) =>
                o.id.equals(id) &
                (claimedAt == null
                    ? const Constant<bool>(true)
                    : o.status.equalsValue(OutboxStatus.inFlight) &
                        o.inFlightAt.equals(claimedAt)),
          ))
        .write(
          const MutationOutboxCompanion(
            status: Value(OutboxStatus.succeeded),
            lastError: Value(null),
            inFlightAt: Value(null),
          ),
        )
        .then((rows) => rows > 0);
  }

  Future<bool> markFailed(
    int id,
    String error,
    DateTime nextAttempt, {
    DateTime? claimedAt,
  }) {
    return (update(mutationOutbox)
          ..where(
            (o) =>
                o.id.equals(id) &
                (claimedAt == null
                    ? const Constant<bool>(true)
                    : o.status.equalsValue(OutboxStatus.inFlight) &
                        o.inFlightAt.equals(claimedAt)),
          ))
        .write(
          MutationOutboxCompanion(
            status: const Value(OutboxStatus.pending),
            lastError: Value(error),
            nextAttemptAt: Value(nextAttempt),
            inFlightAt: const Value(null),
          ),
        )
        .then((rows) => rows > 0);
  }

  Future<bool> markDeadLetter(int id, String error, {DateTime? claimedAt}) {
    return (update(mutationOutbox)
          ..where(
            (o) =>
                o.id.equals(id) &
                (claimedAt == null
                    ? const Constant<bool>(true)
                    : o.status.equalsValue(OutboxStatus.inFlight) &
                        o.inFlightAt.equals(claimedAt)),
          ))
        .write(
          MutationOutboxCompanion(
            status: const Value(OutboxStatus.deadLetter),
            lastError: Value(error),
            inFlightAt: const Value(null),
          ),
        )
        .then((rows) => rows > 0);
  }

  /// Resets one `deadLetter` row back to [OutboxStatus.pending] with
  /// `attempts = 0` so a user can manually retry it.
  Future<bool> retryDeadLetter(
    int id, {
    DateTime? now,
    String? ownerUserId,
  }) {
    final retryAt = now ?? DateTime.now();
    return (update(mutationOutbox)
          ..where(
            (o) =>
                o.id.equals(id) &
                o.status.equalsValue(OutboxStatus.deadLetter) &
                _ownedBy(o, ownerUserId),
          ))
        .write(
          MutationOutboxCompanion(
            status: const Value<OutboxStatus>(OutboxStatus.pending),
            attempts: const Value<int>(0),
            lastError: const Value<String?>(null),
            inFlightAt: const Value<DateTime?>(null),
            nextAttemptAt: Value<DateTime>(retryAt),
          ),
        )
        .then((rows) => rows > 0);
  }

  /// Resets all `deadLetter` rows owned by [ownerUserId] back to
  /// [OutboxStatus.pending] with `attempts = 0` and returns the count reset.
  Future<int> retryAllDeadLetters({
    DateTime? now,
    String? ownerUserId,
  }) {
    final retryAt = now ?? DateTime.now();
    return (update(mutationOutbox)
          ..where(
            (o) =>
                o.status.equalsValue(OutboxStatus.deadLetter) &
                _ownedBy(o, ownerUserId),
          ))
        .write(
          MutationOutboxCompanion(
            status: const Value<OutboxStatus>(OutboxStatus.pending),
            attempts: const Value<int>(0),
            lastError: const Value<String?>(null),
            inFlightAt: const Value<DateTime?>(null),
            nextAttemptAt: Value<DateTime>(retryAt),
          ),
        );
  }

  Future<int> deleteSucceeded() {
    return (delete(mutationOutbox)
          ..where((o) => o.status.equalsValue(OutboxStatus.succeeded)))
        .go();
  }

  Expression<bool> _ownedBy(MutationOutbox table, String? ownerUserId) {
    var legacyGuard = table.ownerUserId.isNull();
    for (final prefix in _strictOwnerPrefixes) {
      legacyGuard = legacyGuard & table.operation.like('$prefix%').not();
    }
    if (ownerUserId == null) return legacyGuard;
    return table.ownerUserId.equals(ownerUserId) | legacyGuard;
  }

  String _ownerSql(String? ownerUserId) {
    final notLikes = _strictOwnerPrefixes
        .map((p) => " AND operation NOT LIKE '$p%'")
        .join();
    return ownerUserId == null
        ? 'owner_user_id IS NULL$notLikes'
        : '(owner_user_id = ? OR (owner_user_id IS NULL$notLikes))';
  }
}
