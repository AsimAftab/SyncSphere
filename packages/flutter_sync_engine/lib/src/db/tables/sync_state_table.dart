import 'package:drift/drift.dart';

/// Tracks the last successful exchange timestamp per resource (e.g. `server`).
@DataClassName('SyncStateRow')
class SyncState extends Table {
  TextColumn get resource => text()();
  DateTimeColumn get lastSyncedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{resource};
}
