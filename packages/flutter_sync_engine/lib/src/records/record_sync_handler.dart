import 'dart:convert';

import 'package:sync_sphere_sdk/src/core/mutation_handler.dart';
import 'package:sync_sphere_sdk/src/db/daos/outbox_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/pending_uploads_dao.dart';
import 'package:sync_sphere_sdk/src/db/sync_database.dart';
import 'package:sync_sphere_sdk/src/records/offline_records.dart';

typedef ReverseGeocoder = Future<String?> Function(double lat, double lng);
typedef RequestBodyTransform = Future<Map<String, dynamic>> Function(
  Map<String, dynamic> queuedBody,
);

String coordinatesAddress(double lat, double lng) =>
    '${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}';

/// Default row extractor that supports both `{ "success": true, "data": { ... } }`
/// envelopes and plain `{ "id": "...", ... }` JSON object responses.
Map<String, dynamic>? defaultServerRowExtractor(Object? responseBody) {
  if (responseBody is Map<String, dynamic>) {
    final data = responseBody['data'];
    if (data is Map<String, dynamic>) return data;
    if (responseBody['id'] is String) return responseBody;
  }
  return null;
}

/// Sends a create, update, or patch queued through [OfflineRecords] and
/// reconciles the server's response into local storage and `IdRemaps`.
class RecordSyncHandler extends PreparedMutationHandler {
  RecordSyncHandler({
    required this.operation,
    required this.records,
    required this.ids,
    required this.outbox,
    required this.updateEndpoint,
    required this.onSettled,
    Map<String, dynamic>? Function(Object? responseBody)? serverRow,
    this.geocoder,
    this.transformBody,
    this.droppedKeys = const <String>{},
  }) : serverRow = serverRow ?? defaultServerRowExtractor;

  @override
  final String operation;

  final OfflineRecords records;
  final PendingUploadsDao ids;
  final OutboxDao outbox;
  final ReverseGeocoder? geocoder;
  final RequestBodyTransform? transformBody;
  final String Function(String serverId) updateEndpoint;
  final Map<String, dynamic>? Function(Object? responseBody) serverRow;
  final void Function() onSettled;
  final Set<String> droppedKeys;

  bool get _isCreate => operation == records.createOperation;

  @override
  Future<PreparedMutationRequest> prepareRequest({
    required OutboxEntry entry,
  }) async {
    final standard = PreparedMutationRequest.json(entry);
    final data = standard.data;
    final body = data is Map<String, dynamic> ? await _sendable(data) : data;
    if (_isCreate) {
      return PreparedMutationRequest(data: body, options: standard.options);
    }
    final queuedId = entry.localEntityId;
    if (queuedId == null) {
      throw const PermanentSyncFailure('A queued edit has no record.');
    }
    final serverId = await ids.resolveId(queuedId);
    if (serverId == null) {
      final createWaiting = await outbox.hasActiveOperationFor(
        operation: records.createOperation,
        localEntityId: queuedId,
        ownerUserId: entry.ownerUserId,
      );
      if (createWaiting) throw const DeferredSync('record not created yet');
      throw const PermanentSyncFailure(
        'The record this edit belongs to was never created.',
      );
    }
    return PreparedMutationRequest(
      data: body,
      options: standard.options,
      endpoint: updateEndpoint(serverId),
    );
  }

  Future<Map<String, dynamic>> _sendable(Map<String, dynamic> queued) async {
    var body = <String, dynamic>{
      for (final e in queued.entries)
        if (!e.key.startsWith('_') && !droppedKeys.contains(e.key))
          e.key: e.value,
    };
    final lat = body['latitude'];
    final lng = body['longitude'];
    if (queued[kRecordAddressPendingKey] == true &&
        lat is num &&
        lng is num &&
        geocoder != null) {
      body['address'] = await geocoder!(lat.toDouble(), lng.toDouble()) ??
          coordinatesAddress(lat.toDouble(), lng.toDouble());
    }
    if (transformBody != null) {
      body = await transformBody!(body);
    }
    return body;
  }

  @override
  Future<void> onSuccess({
    required OutboxEntry entry,
    required Object? responseBody,
  }) async {
    final row = serverRow(responseBody);
    if (row != null) {
      final localId = entry.localEntityId;
      final serverId = row['id'];
      if (_isCreate && localId != null && serverId is String) {
        await ids.recordRemap(localId, serverId);
      }
      await records.upsert(row);
    }
    onSettled();
  }

  @override
  Future<void> onDeadLetter({
    required OutboxEntry entry,
    required String error,
  }) async {
    final body = _decode(entry.payloadJson);
    await records.recordFailure(
      isCreate: _isCreate,
      name: (body?['name'] ?? body?['_name']) as String?,
      at: entry.createdAt,
      error: error,
    );
    onSettled();
  }

  static Map<String, dynamic>? _decode(String json) {
    try {
      final decoded = jsonDecode(json);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }
}
