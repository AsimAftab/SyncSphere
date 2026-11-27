import 'package:drift/drift.dart';

/// Status of a queued mutation as it moves through the sync engine.
enum OutboxStatus { pending, inFlight, succeeded, failed, deadLetter }

/// Conflict-resolution policy for a single mutation. Most field writes are
/// last-write-wins; accounting-touching writes (collections, expense claims,
/// stock-checked orders) flag [serverAuthoritative] so the backend is the
/// final authority.
enum ConflictPolicy { lastWriteWins, serverAuthoritative }

@DataClassName('OutboxEntry')
class MutationOutbox extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// Logical operation key — used by feature handlers to know how to apply
  /// the result back to local tables. e.g. `collections.create`.
  TextColumn get operation => text()();

  /// HTTP verb, plain string (`POST`, `PATCH`, `DELETE`, etc.).
  TextColumn get method => text()();

  /// Endpoint path (relative to API base URL). e.g. `/collections`.
  TextColumn get endpoint => text()();

  /// Request body as JSON. Empty string for body-less requests.
  TextColumn get payloadJson => text().withDefault(const Constant(''))();

  /// Optional ID of the local row this mutation is updating, so the
  /// repository can reconcile success/failure back to the right record.
  TextColumn get localEntityId => text().nullable()();

  /// Authenticated user that created this mutation.
  ///
  /// Null is reserved for legacy/global operations. User-owned rows are only
  /// drained while that same account is active.
  TextColumn get ownerUserId => text().nullable()();

  /// Idempotency key sent to backend (`Idempotency-Key`) to dedupe retries.
  TextColumn get idempotencyKey => text()();

  IntColumn get attempts => integer().withDefault(const Constant(0))();
  TextColumn get status => textEnum<OutboxStatus>().withDefault(
        Constant(OutboxStatus.pending.name),
      )();
  TextColumn get conflictPolicy => textEnum<ConflictPolicy>().withDefault(
        Constant(ConflictPolicy.lastWriteWins.name),
      )();
  TextColumn get lastError => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get nextAttemptAt =>
      dateTime().withDefault(currentDateAndTime)();

  /// Start of the current claim lease. A crashed sender's expired lease may be
  /// returned to pending; active leases are never reset blindly.
  DateTimeColumn get inFlightAt => dateTime().nullable()();
}
