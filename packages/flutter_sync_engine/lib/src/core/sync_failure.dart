import 'dart:convert';

import 'package:sync_sphere_sdk/src/core/server_message_filter.dart';

/// Coarse failure classification for UI rendering and retry decisions.
enum SyncFailureKind {
  /// The request never completed — no network, timeout, dropped socket.
  transport,

  /// The server understood it and refused: a 4xx not covered below.
  rejected,

  /// A 409 conflict.
  conflict,

  /// A 403 permission denial.
  permission,

  /// A 404 — target entity is gone.
  notFound,

  /// A 5xx server failure.
  server,

  /// The client could not build or reconcile the request (missing file, etc.).
  local,

  /// Legacy prose or unclassified failure.
  unknown,
}

/// Versioned, structured representation of a sync failure persisted in SQLite
/// `TEXT` columns (`v: 1`).
class SyncFailure {
  const SyncFailure({
    required this.kind,
    this.code,
    this.serverMessage,
    this.status,
  });

  /// Decodes a stored `syncError` string. Never throws; legacy non-JSON prose
  /// is automatically passed through [humanServerMessage].
  factory SyncFailure.decode(String? stored) {
    if (stored == null || stored.trim().isEmpty) {
      return const SyncFailure(kind: SyncFailureKind.unknown);
    }
    try {
      final decoded = jsonDecode(stored);
      if (decoded is Map<String, dynamic> && decoded['v'] == 1) {
        return SyncFailure(
          kind: _kindByName(decoded['kind'] as String?),
          code: decoded['code'] as String?,
          serverMessage: decoded['msg'] as String?,
          status: decoded['status'] as int?,
        );
      }
    } on FormatException {
      // Legacy non-JSON row — fall through to humanServerMessage filter.
    }
    return SyncFailure(
      kind: SyncFailureKind.unknown,
      serverMessage: humanServerMessage(stored),
    );
  }

  final SyncFailureKind kind;
  final String? code;
  final String? serverMessage;
  final int? status;

  /// Whether retrying could plausibly change the outcome.
  bool get isRetryable =>
      kind == SyncFailureKind.transport || kind == SyncFailureKind.server;

  /// Encodes this failure as a compact JSON string for persistence.
  String encode() => jsonEncode(<String, dynamic>{
        'v': 1,
        'kind': kind.name,
        if (code != null) 'code': code,
        if (serverMessage != null) 'msg': serverMessage,
        if (status != null) 'status': status,
      });

  static SyncFailureKind kindForStatus(int? status) {
    if (status == null) return SyncFailureKind.transport;
    if (status >= 500) return SyncFailureKind.server;
    return switch (status) {
      403 => SyncFailureKind.permission,
      404 => SyncFailureKind.notFound,
      409 => SyncFailureKind.conflict,
      >= 400 => SyncFailureKind.rejected,
      _ => SyncFailureKind.unknown,
    };
  }

  static SyncFailureKind _kindByName(String? name) {
    for (final kind in SyncFailureKind.values) {
      if (kind.name == name) return kind;
    }
    return SyncFailureKind.unknown;
  }
}
