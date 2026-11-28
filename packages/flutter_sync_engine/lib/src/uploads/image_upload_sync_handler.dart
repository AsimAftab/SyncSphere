import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import 'package:sync_sphere_sdk/src/core/mutation_handler.dart';
import 'package:sync_sphere_sdk/src/db/daos/outbox_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/pending_uploads_dao.dart';
import 'package:sync_sphere_sdk/src/db/sync_database.dart';
import 'package:sync_sphere_sdk/src/db/tables/pending_uploads_table.dart';
import 'package:sync_sphere_sdk/src/uploads/durable_image_storage.dart';
import 'package:sync_sphere_sdk/src/uploads/image_validation.dart';
import 'package:sync_sphere_sdk/src/uploads/pending_uploads.dart';

/// Sends one queued photo/file change (`PendingUploadQueue`), resolving
/// `local_<uuid>` record IDs via [IdRemaps] and building a fresh multipart
/// `FormData` body from [DurableImageStorage] on every attempt.
class ImageUploadSyncHandler extends PreparedMutationHandler {
  ImageUploadSyncHandler({
    required PendingUploadsDao dao,
    required OutboxDao outbox,
    required DurableImageStorage storage,
    required Map<String, ImageGalleryRoutes> galleries,
    Map<String, ImageUploadedHook> onUploaded =
        const <String, ImageUploadedHook>{},
    this.fileFieldName = 'image',
    this.slotFieldName = 'imageNumber',
  })  : _dao = dao,
        _outbox = outbox,
        _storage = storage,
        _galleries = galleries,
        _onUploaded = onUploaded;

  final PendingUploadsDao _dao;
  final OutboxDao _outbox;
  final DurableImageStorage _storage;
  final Map<String, ImageGalleryRoutes> _galleries;
  final Map<String, ImageUploadedHook> _onUploaded;
  final String fileFieldName;
  final String slotFieldName;

  @override
  String get operation => kImageUploadOperation;

  @override
  Future<PreparedMutationRequest> prepareRequest({
    required OutboxEntry entry,
  }) async {
    final row = await _rowFor(entry);
    if (row == null) {
      throw const PermanentSyncFailure('The queued photo change is gone.');
    }
    final routes = _galleries[row.module];
    if (routes == null) {
      throw PermanentSyncFailure('No gallery routes for ${row.module}.');
    }

    final target = await _dao.resolveId(row.entityId);
    if (target == null) {
      final createWaiting = await _outbox.hasActiveForLocalEntity(
        localEntityId: row.entityId,
        ownerUserId: entry.ownerUserId,
      );
      if (createWaiting) throw const DeferredSync('record not created yet');
      throw const PermanentSyncFailure(
        'The record this photo belongs to was never created.',
      );
    }

    final options = Options(
      method: entry.method,
      headers: <String, String>{'Idempotency-Key': entry.idempotencyKey},
    );
    switch (row.action) {
      case PendingUploadAction.remove:
        return PreparedMutationRequest(
          data: null,
          options: options,
          endpoint: routes.remove(target, row.slot),
        );
      case PendingUploadAction.upload:
        final path = row.durablePath;
        if (path == null) {
          throw const PermanentSyncFailure('The queued photo has no file.');
        }
        try {
          final file = await _storage.requireStoredFile(path);
          final name = p.basename(file.path);
          return PreparedMutationRequest(
            data: FormData.fromMap(<String, Object>{
              slotFieldName: row.slot.toString(),
              fileFieldName: await MultipartFile.fromFile(
                file.path,
                filename: name,
                contentType: imageMediaTypeForFilename(name),
              ),
            }),
            options: options.copyWith(
              contentType: Headers.multipartFormDataContentType,
            ),
            endpoint: routes.upload(target),
          );
        } on DurableImageException catch (e) {
          throw PermanentSyncFailure(e.message, cause: e);
        }
    }
  }

  @override
  Future<void> onSuccess({
    required OutboxEntry entry,
    required Object? responseBody,
  }) async {
    final row = await _rowFor(entry);
    if (row == null) return;
    if (row.action == PendingUploadAction.upload) {
      await _onUploaded[row.module]?.call(row.entityId, responseBody);
    }
    await _dao.deleteById(row.id);
    final path = row.durablePath;
    if (path == null) return;
    try {
      await _storage.deleteStoredImage(path);
    } on Object {
      // Leftover file only costs local space; server upload already succeeded.
    }
  }

  @override
  Future<void> onDeadLetter({
    required OutboxEntry entry,
    required String error,
  }) async {
    final row = await _rowFor(entry);
    if (row == null) return;
    await _dao.markFailed(row.id, error);
  }

  Future<PendingUploadRow?> _rowFor(OutboxEntry entry) async {
    final id = _pendingId(entry);
    return id == null ? null : _dao.findById(id);
  }

  int? _pendingId(OutboxEntry entry) {
    try {
      final decoded = jsonDecode(entry.payloadJson);
      if (decoded is Map && decoded['pendingUploadId'] is int) {
        return decoded['pendingUploadId'] as int;
      }
    } on FormatException {
      // Unreadable row is reported as gone.
    }
    return null;
  }
}
