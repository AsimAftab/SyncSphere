import 'package:drift/drift.dart';

import 'package:sync_sphere_sdk/src/db/sync_database.dart';
import 'package:sync_sphere_sdk/src/db/tables/pending_uploads_table.dart';

part 'pending_uploads_dao.g.dart';

/// Prefix every ID minted for a record created offline carries until the
/// server issues its own ID.
const String kLocalIdPrefix = 'local_';

bool isLocalId(String id) => id.startsWith(kLocalIdPrefix);

@DriftAccessor(tables: <Type>[PendingUploads, IdRemaps])
class PendingUploadsDao extends DatabaseAccessor<SyncDatabase>
    with _$PendingUploadsDaoMixin {
  PendingUploadsDao(super.db);

  Future<int> insertRow(PendingUploadsCompanion row) =>
      into(pendingUploads).insert(row);

  Future<PendingUploadRow?> findById(int id) =>
      (select(pendingUploads)..where((u) => u.id.equals(id))).getSingleOrNull();

  Stream<List<PendingUploadRow>> watchFor(
    String module,
    List<String> entityIds,
  ) {
    return (select(pendingUploads)
          ..where((u) => u.module.equals(module) & u.entityId.isIn(entityIds))
          ..orderBy(<OrderingTerm Function(PendingUploads)>[
            (u) => OrderingTerm(expression: u.id),
          ]))
        .watch();
  }

  Future<List<PendingUploadRow>> listFor(
    String module,
    List<String> entityIds,
  ) {
    return (select(pendingUploads)
          ..where((u) => u.module.equals(module) & u.entityId.isIn(entityIds))
          ..orderBy(<OrderingTerm Function(PendingUploads)>[
            (u) => OrderingTerm(expression: u.id),
          ]))
        .get();
  }

  Future<void> markFailed(int id, String error) {
    return (update(pendingUploads)..where((u) => u.id.equals(id))).write(
      PendingUploadsCompanion(error: Value<String?>(error)),
    );
  }

  Future<void> clearFailure(int id) {
    return (update(pendingUploads)..where((u) => u.id.equals(id))).write(
      const PendingUploadsCompanion(error: Value<String?>(null)),
    );
  }

  Future<int> deleteById(int id) =>
      (delete(pendingUploads)..where((u) => u.id.equals(id))).go();

  /// Durable paths still referenced by a waiting upload, so callers deleting
  /// files never remove one that is about to be sent.
  Future<Set<String>> referencedPaths() async {
    final rows = await (selectOnly(pendingUploads)
          ..addColumns(<Expression<Object>>[pendingUploads.durablePath])
          ..where(pendingUploads.durablePath.isNotNull()))
        .get();
    return rows
        .map((r) => r.read(pendingUploads.durablePath))
        .whereType<String>()
        .toSet();
  }

  // ── Local → server IDs ────────────────────────────────────────────────────

  Future<void> recordRemap(String localId, String serverId) {
    return into(idRemaps).insertOnConflictUpdate(
      IdRemapsCompanion.insert(localId: localId, serverId: serverId),
    );
  }

  /// The ID to send a request to: [id] itself unless it is a `local_<uuid>`,
  /// in which case the server's ID for it, or `null` while the create has not
  /// synced yet.
  Future<String?> resolveId(String id) async {
    if (!isLocalId(id)) return id;
    final row = await (select(idRemaps)
          ..where((r) => r.localId.equals(id)))
        .getSingleOrNull();
    return row?.serverId;
  }

  /// Every local ID that was remapped to [serverId].
  Future<List<String>> localIdsFor(String serverId) async {
    final rows = await (select(idRemaps)
          ..where((r) => r.serverId.equals(serverId)))
        .get();
    return rows.map((r) => r.localId).toList(growable: false);
  }
}
