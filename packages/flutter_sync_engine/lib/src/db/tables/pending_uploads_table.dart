import 'package:drift/drift.dart';

/// What a [PendingUploads] row will do to its slot once it is sent.
enum PendingUploadAction { upload, remove }

/// A photo/file change made while the server could not be reached, waiting to
/// be sent: one row per slot, drained through `mutation_outbox` by
/// `ImageUploadSyncHandler`.
@DataClassName('PendingUploadRow')
class PendingUploads extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// Logical gallery module name, e.g. `customers`, `collections`.
  TextColumn get module => text()();

  /// Record ID when queued — may be a `local_<uuid>` for an offline create.
  TextColumn get entityId => text()();

  /// 1-indexed gallery slot, matching `imageNumber`.
  IntColumn get slot => integer()();

  TextColumn get action => textEnum<PendingUploadAction>()();

  /// The durable copy (`DurableImageStorage`) to send. Null for a remove.
  TextColumn get durablePath => text().nullable()();

  TextColumn get ownerUserId => text().nullable()();

  /// `SyncFailure.encode()` once the upload dead-lettered; null while waiting.
  TextColumn get error => text().nullable()();

  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

/// Maps a record created offline under a `local_<uuid>` to the `serverId`
/// issued once the create mutation synced.
@DataClassName('IdRemapRow')
class IdRemaps extends Table {
  TextColumn get localId => text()();
  TextColumn get serverId => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{localId};
}
