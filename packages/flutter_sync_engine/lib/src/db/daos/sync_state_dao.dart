import 'package:drift/drift.dart';

import 'package:sync_sphere_sdk/src/db/sync_database.dart';
import 'package:sync_sphere_sdk/src/db/tables/sync_state_table.dart';

part 'sync_state_dao.g.dart';

@DriftAccessor(tables: <Type>[SyncState])
class SyncStateDao extends DatabaseAccessor<SyncDatabase>
    with _$SyncStateDaoMixin {
  SyncStateDao(super.db);

  Future<void> upsert(SyncStateCompanion entry) {
    return into(syncState).insertOnConflictUpdate(entry);
  }

  Future<SyncStateRow?> getByResource(String resource) {
    return (select(syncState)..where((s) => s.resource.equals(resource)))
        .getSingleOrNull();
  }

  Stream<SyncStateRow?> watch(String resource) {
    return (select(syncState)..where((s) => s.resource.equals(resource)))
        .watchSingleOrNull();
  }
}
