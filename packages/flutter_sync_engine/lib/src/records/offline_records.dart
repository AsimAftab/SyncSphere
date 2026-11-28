import 'dart:convert';

import 'package:drift/drift.dart';

import 'package:sync_sphere_sdk/src/core/queued_write.dart';
import 'package:sync_sphere_sdk/src/db/daos/lookup_cache_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/outbox_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/pending_uploads_dao.dart';
import 'package:sync_sphere_sdk/src/db/sync_database.dart';
import 'package:sync_sphere_sdk/src/db/tables/mutation_outbox_table.dart';

/// Body key marking a queued write whose address or derived field is pending
/// online enrichment. Local only: stripped before the request is sent.
const String kRecordAddressPendingKey = '_addressPending';

/// A create, update, or patch still waiting in the outbox, as a screen lays it
/// over the saved list.
class PendingRecordWrite {
  const PendingRecordWrite({
    required this.id,
    required this.body,
    required this.isCreate,
    this.isPatch = false,
  });

  final String id;
  final Map<String, dynamic> body;
  final bool isCreate;
  final bool isPatch;
}

/// Manages one module's cached server records and optimistic offline writes
/// (creates, full updates, and partial patches).
class OfflineRecords {
  OfflineRecords({
    required LookupCacheDao cache,
    required OutboxDao outbox,
    required PendingUploadsDao ids,
    required this.listKey,
    required this.createOperation,
    required this.updateOperation,
    String? Function()? currentOwnerUserId,
    this.patchOperations = const <String>[],
  })  : _cache = cache,
        _outbox = outbox,
        _ids = ids,
        _owner = currentOwnerUserId ?? _defaultOwner;

  final LookupCacheDao _cache;
  final OutboxDao _outbox;
  final PendingUploadsDao _ids;
  final String? Function() _owner;

  final String listKey;
  final String createOperation;
  final String updateOperation;
  final List<String> patchOperations;

  String get _failuresKey => '$listKey:syncFailures';

  static String? _defaultOwner() => null;

  // ── The saved list ──────────────────────────────────────────────────────

  Future<List<Map<String, dynamic>>?> rows() async {
    final value = await _cache.read(listKey);
    if (value is! List) return null;
    return value.whereType<Map<String, dynamic>>().toList();
  }

  Future<void> replaceAll(List<Object?> rows) => _cache.put(listKey, rows);

  Future<void> upsert(Map<String, dynamic> row) async {
    final id = row['id'];
    if (id is! String) return;
    final saved = await rows() ?? <Map<String, dynamic>>[];
    final at = saved.indexWhere((r) => r['id'] == id);
    if (at < 0) {
      saved.insert(0, row);
    } else {
      saved[at] = row;
    }
    await _cache.put(listKey, saved);
  }

  Future<void> upsertAll(List<Map<String, dynamic>> page) async {
    if (page.isEmpty) return;
    final saved = await rows() ?? <Map<String, dynamic>>[];
    final at = <Object?, int>{
      for (var i = 0; i < saved.length; i++) saved[i]['id']: i,
    };
    final fresh = <Map<String, dynamic>>[];
    for (final row in page) {
      final i = at[row['id']];
      if (i == null) {
        fresh.add(row);
      } else {
        saved[i] = row;
      }
    }
    await _cache.put(listKey, <Object?>[...fresh, ...saved]);
  }

  Future<void> remove(String id) async {
    final saved = await rows();
    if (saved == null) return;
    await _cache.put(listKey, saved.where((r) => r['id'] != id).toList());
  }

  // ── What is waiting ─────────────────────────────────────────────────────

  Future<List<PendingRecordWrite>> pending() async {
    final entries = await _outbox.activeForOperations(
      <String>[
        createOperation,
        updateOperation,
        ...patchOperations,
      ],
      ownerUserId: _owner(),
    );
    return <PendingRecordWrite>[
      for (final e in entries)
        if (e.localEntityId case final id?)
          if (_decode(e.payloadJson) case final body?)
            PendingRecordWrite(
              id: id,
              body: body,
              isCreate: e.operation == createOperation,
              isPatch: patchOperations.contains(e.operation),
            ),
    ];
  }

  /// Overlays queued creates, updates, and patches onto [rows], automatically
  /// resolving `local_<uuid>` IDs to their server IDs when the create has
  /// already landed.
  Future<List<T>> overlay<T>(
    List<T> rows, {
    required String Function(T record) idOf,
    required T Function(String id, Map<String, dynamic> body, T? base) fromBody,
    T Function(T base, Map<String, dynamic> patch)? applyPatch,
  }) async {
    final result = List<T>.of(rows);
    for (final write in await pending()) {
      final id = isLocalId(write.id)
          ? (await _ids.resolveId(write.id) ?? write.id)
          : write.id;
      final at = result.indexWhere((r) => idOf(r) == id);
      if (write.isPatch) {
        if (at >= 0 && applyPatch != null) {
          result[at] = applyPatch(result[at], write.body);
        }
      } else if (at >= 0) {
        result[at] = fromBody(id, write.body, result[at]);
      } else if (write.isCreate) {
        result.insert(0, fromBody(id, write.body, null));
      }
    }
    return result;
  }

  Future<String?> serverIdFor(String id) => _ids.resolveId(id);

  // ── Queueing ────────────────────────────────────────────────────────────

  Future<String> queueCreate({
    required String endpoint,
    required Map<String, dynamic> body,
    String? idempotencyKey,
    ConflictPolicy conflictPolicy = ConflictPolicy.lastWriteWins,
  }) async {
    final key = idempotencyKey ?? generateUuidV4();
    final localId = '$kLocalIdPrefix$key';
    await _outbox.enqueue(
      MutationOutboxCompanion.insert(
        operation: createOperation,
        method: 'POST',
        endpoint: endpoint,
        payloadJson: Value<String>(jsonEncode(body)),
        idempotencyKey: key,
        localEntityId: Value<String?>(localId),
        ownerUserId: Value<String?>(_owner()),
        conflictPolicy: Value<ConflictPolicy>(conflictPolicy),
      ),
    );
    return localId;
  }

  /// Rewrites the queued create of [localId] with [body] — only while it has
  /// never been tried (`attempts == 0`). Returns `false` once an attempt has
  /// been sent so the server's idempotent cache cannot silently swallow edits.
  Future<bool> rewriteQueuedCreate(
    String localId,
    Map<String, dynamic> body,
  ) =>
      _outbox.rewriteUnsentPayload(
        operation: createOperation,
        localEntityId: localId,
        payloadJson: jsonEncode(body),
        ownerUserId: _owner(),
      );

  /// Queues an edit to [id]. Coalesces into an unsent create or unsent update
  /// when `attempts == 0`; otherwise enqueues a dedicated `PATCH` that will
  /// resolve `local_<uuid>` to `serverId` at send time.
  Future<void> queueUpdate({
    required String id,
    required String endpoint,
    required Map<String, dynamic> body,
  }) async {
    final owner = _owner();
    final payload = jsonEncode(body);
    if (isLocalId(id) &&
        await _outbox.rewriteUnsentPayload(
          operation: createOperation,
          localEntityId: id,
          payloadJson: payload,
          ownerUserId: owner,
        )) {
      return;
    }
    if (await _outbox.rewriteUnsentPayload(
      operation: updateOperation,
      localEntityId: id,
      payloadJson: payload,
      ownerUserId: owner,
    )) {
      return;
    }
    await _outbox.enqueue(
      MutationOutboxCompanion.insert(
        operation: updateOperation,
        method: 'PATCH',
        endpoint: endpoint,
        payloadJson: Value<String>(payload),
        idempotencyKey: generateUuidV4(),
        localEntityId: Value<String?>(id),
        ownerUserId: Value<String?>(owner),
      ),
    );
  }

  Future<void> queuePatch({
    required String operation,
    required String id,
    required String endpoint,
    required Map<String, dynamic> body,
    String method = 'PATCH',
  }) async {
    assert(patchOperations.contains(operation), 'not a patch operation');
    final owner = _owner();
    final payload = jsonEncode(body);
    if (await _outbox.rewriteUnsentPayload(
      operation: operation,
      localEntityId: id,
      payloadJson: payload,
      ownerUserId: owner,
    )) {
      return;
    }
    await _outbox.enqueue(
      MutationOutboxCompanion.insert(
        operation: operation,
        method: method,
        endpoint: endpoint,
        payloadJson: Value<String>(payload),
        idempotencyKey: generateUuidV4(),
        localEntityId: Value<String?>(id),
        ownerUserId: Value<String?>(owner),
      ),
    );
  }

  Future<void> dropQueuedUpdate(String id) =>
      _outbox.deleteCancellableForLocalEntity(
        operation: updateOperation,
        localEntityId: id,
        ownerUserId: _owner(),
      );

  /// Discards an offline-created record (`local_<uuid>`) and any queued edits
  /// or patches for it, provided the create has not yet been sent.
  ///
  /// Throws [QueuedWriteAlreadySendingException] if the create is currently
  /// in-flight or has already been attempted.
  Future<void> discardUnsentCreate(String localId) async {
    assert(isLocalId(localId), 'discardUnsentCreate requires a local_<uuid>');
    final owner = _owner();
    final active = await _outbox.activeForOperations(
      <String>[createOperation],
      ownerUserId: owner,
    );
    final match = active.where((e) => e.localEntityId == localId).toList();
    if (match.isEmpty) return;
    final createEntry = match.first;
    if (createEntry.status != OutboxStatus.pending ||
        createEntry.attempts > 0) {
      throw const QueuedWriteAlreadySendingException();
    }
    await _outbox.deleteCancellableForLocalEntity(
      operation: createOperation,
      localEntityId: localId,
      ownerUserId: owner,
    );
    await _outbox.deleteCancellableForLocalEntity(
      operation: updateOperation,
      localEntityId: localId,
      ownerUserId: owner,
    );
    for (final patchOp in patchOperations) {
      await _outbox.deleteCancellableForLocalEntity(
        operation: patchOp,
        localEntityId: localId,
        ownerUserId: owner,
      );
    }
  }

  // ── Refusals ────────────────────────────────────────────────────────────

  Future<void> recordFailure({
    required bool isCreate,
    required String? name,
    required DateTime at,
    required String error,
  }) async {
    final existing = await _cache.read(_failuresKey);
    await _cache.put(_failuresKey, <Object?>[
      if (existing is List) ...existing,
      <String, Object?>{
        'isCreate': isCreate,
        'name': name,
        'at': at.toUtc().toIso8601String(),
        'error': error,
      },
    ]);
  }

  Future<List<RecordSyncFailure>> failures() async {
    final stored = await _cache.read(_failuresKey);
    if (stored is! List) return const <RecordSyncFailure>[];
    return <RecordSyncFailure>[
      for (final item in stored.whereType<Map<String, dynamic>>())
        if (DateTime.tryParse('${item['at']}') case final at?)
          RecordSyncFailure(
            isCreate: item['isCreate'] == true,
            name: item['name'] as String?,
            at: at.toLocal(),
            syncError: '${item['error']}',
          ),
    ];
  }

  Future<void> dismissFailures() => _cache.put(_failuresKey, const <Object>[]);

  static Map<String, dynamic>? _decode(String json) {
    try {
      final decoded = jsonDecode(json);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }
}

class RecordSyncFailure {
  const RecordSyncFailure({
    required this.isCreate,
    required this.name,
    required this.at,
    required this.syncError,
  });

  final bool isCreate;
  final String? name;
  final DateTime at;
  final String syncError;
}
