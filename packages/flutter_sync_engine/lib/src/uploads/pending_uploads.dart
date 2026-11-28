import 'dart:convert';

import 'package:drift/drift.dart';

import 'package:sync_sphere_sdk/src/core/queued_write.dart';
import 'package:sync_sphere_sdk/src/db/daos/outbox_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/pending_uploads_dao.dart';
import 'package:sync_sphere_sdk/src/db/sync_database.dart';
import 'package:sync_sphere_sdk/src/db/tables/mutation_outbox_table.dart';
import 'package:sync_sphere_sdk/src/db/tables/pending_uploads_table.dart';
import 'package:sync_sphere_sdk/src/uploads/durable_image_storage.dart';

/// Outbox operation key for queued photo/file slot mutations.
const String kImageUploadOperation = 'uploads.image';

/// Endpoint builder pair for a slot-based gallery (`POST /:id/images` with
/// `imageNumber`, and `DELETE /:id/images/:slot`).
class ImageGalleryRoutes {
  const ImageGalleryRoutes({required this.upload, required this.remove});

  final String Function(String entityId) upload;
  final String Function(String entityId, int slot) remove;
}

typedef ImageUploadedHook = Future<void> Function(
  String entityId,
  Object? responseBody,
);

/// Queues slot-based image uploads and removals while offline, writing both
/// a [PendingUploads] row (for UI overlays) and a [MutationOutbox] row (for
/// background delivery) inside a single SQLite transaction.
class PendingUploadQueue {
  PendingUploadQueue({
    required SyncDatabase db,
    required DurableImageStorage storage,
    String? Function()? currentOwnerUserId,
  })  : _db = db,
        _storage = storage,
        _currentOwnerUserId = currentOwnerUserId ?? _defaultOwner;

  final SyncDatabase _db;
  final DurableImageStorage _storage;
  final String? Function() _currentOwnerUserId;

  PendingUploadsDao get _dao => _db.pendingUploadsDao;
  OutboxDao get _outbox => _db.outboxDao;

  static String? _defaultOwner() => null;

  /// Copies [sourcePath] into [DurableImageStorage] (if not already stored),
  /// cancels any unsent waiting operation for the same `(module, entityId, slot)`,
  /// and enqueues an upload.
  Future<int> queueUpload({
    required String module,
    required String entityId,
    required int slot,
    required String sourcePath,
  }) async {
    final path = await _storage.isStoredImage(sourcePath)
        ? sourcePath
        : (await _storage.store(sourcePath: sourcePath)).path;
    return _db.transaction(() async {
      await _cancelWaiting(module, entityId, slot);
      return _enqueue(
        module: module,
        entityId: entityId,
        slot: slot,
        action: PendingUploadAction.upload,
        durablePath: path,
      );
    });
  }

  /// Withdraws any unsent upload in [slot], and enqueues a `DELETE` only when
  /// [serverHasImage] is true.
  Future<void> queueRemove({
    required String module,
    required String entityId,
    required int slot,
    required bool serverHasImage,
  }) {
    return _db.transaction(() async {
      await _cancelWaiting(module, entityId, slot);
      if (!serverHasImage) return;
      await _enqueue(
        module: module,
        entityId: entityId,
        slot: slot,
        action: PendingUploadAction.remove,
      );
    });
  }

  /// Re-enqueues a dead-lettered upload/remove row for another attempt.
  Future<void> retry(int pendingId) async {
    final row = await _dao.findById(pendingId);
    if (row == null) return;
    await _db.transaction(() async {
      await _outbox.deleteCancellableForLocalEntity(
        operation: kImageUploadOperation,
        localEntityId: pendingUploadEntityKey(row.id),
        ownerUserId: row.ownerUserId,
      );
      await _dao.clearFailure(row.id);
      await _outbox.enqueue(_outboxRow(row.id, row.action, row.ownerUserId));
    });
  }

  Stream<List<PendingUploadRow>> watch(String module, List<String> entityIds) =>
      _dao.watchFor(module, entityIds);

  Future<List<PendingUploadRow>> list(String module, List<String> entityIds) =>
      _dao.listFor(module, entityIds);

  Future<void> _cancelWaiting(String module, String entityId, int slot) async {
    final waiting = await _dao.listFor(module, <String>[entityId]);
    for (final row in waiting.where((r) => r.slot == slot)) {
      final cancelled = await _outbox.deleteCancellableForLocalEntity(
        operation: kImageUploadOperation,
        localEntityId: pendingUploadEntityKey(row.id),
        ownerUserId: row.ownerUserId,
      );
      if (cancelled == 0) continue;
      await _dao.deleteById(row.id);
      final path = row.durablePath;
      if (path != null) await _deleteQuietly(path);
    }
  }

  Future<int> _enqueue({
    required String module,
    required String entityId,
    required int slot,
    required PendingUploadAction action,
    String? durablePath,
  }) async {
    final owner = _currentOwnerUserId();
    final id = await _dao.insertRow(
      PendingUploadsCompanion.insert(
        module: module,
        entityId: entityId,
        slot: slot,
        action: action,
        durablePath: Value<String?>(durablePath),
        ownerUserId: Value<String?>(owner),
      ),
    );
    await _outbox.enqueue(_outboxRow(id, action, owner));
    return id;
  }

  MutationOutboxCompanion _outboxRow(
    int pendingId,
    PendingUploadAction action,
    String? owner,
  ) {
    return MutationOutboxCompanion.insert(
      operation: kImageUploadOperation,
      method: action == PendingUploadAction.upload ? 'POST' : 'DELETE',
      endpoint: '',
      payloadJson: Value<String>(
        jsonEncode(<String, Object>{'pendingUploadId': pendingId}),
      ),
      idempotencyKey: generateUuidV4(),
      localEntityId: Value<String?>(pendingUploadEntityKey(pendingId)),
      ownerUserId: Value<String?>(owner),
    );
  }

  Future<void> _deleteQuietly(String path) async {
    try {
      await _storage.deleteStoredImage(path);
    } on Object {
      // Ignore stray cleanup error.
    }
  }
}

String pendingUploadEntityKey(int pendingId) => 'upload_$pendingId';
