// Nominal capability interfaces are used for `is`/`case` pattern matching in
// SyncService without forcing all handlers to implement optional hooks.
// ignore_for_file: one_member_abstracts

import 'dart:convert';

import 'package:dio/dio.dart';

import 'package:sync_sphere_sdk/src/db/sync_database.dart';

/// Fully prepared request body and Dio options for one outbox attempt.
///
/// Built on every retry so multipart bodies backed by durable local files or
/// endpoints dependent on newly-minted server IDs resolve dynamically.
class PreparedMutationRequest {
  const PreparedMutationRequest({
    required this.data,
    required this.options,
    this.endpoint,
  });

  factory PreparedMutationRequest.json(OutboxEntry entry) {
    return PreparedMutationRequest(
      data: entry.payloadJson.isEmpty ? null : jsonDecode(entry.payloadJson),
      options: Options(
        method: entry.method,
        headers: <String, String>{'Idempotency-Key': entry.idempotencyKey},
      ),
    );
  }

  final Object? data;
  final Options options;

  /// Overrides [OutboxEntry.endpoint] when the target path is only known at
  /// send time (e.g. a PATCH or photo upload queued against a `local_<uuid>`).
  final String? endpoint;
}

/// Raised by `prepareRequest` when the entry cannot be sent *yet* but will be
/// sendable later (e.g. waiting for a parent record's offline create to sync).
///
/// Releases the claim untouched without spending an attempt.
class DeferredSync implements Exception {
  const DeferredSync(this.reason);

  final String reason;

  @override
  String toString() => 'DeferredSync: $reason';
}

/// A condition that retries cannot repair, such as a durable upload file
/// having been deleted or a parent record never having been created.
class PermanentSyncFailure implements Exception {
  const PermanentSyncFailure(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

abstract interface class MutationRequestPreparer {
  Future<PreparedMutationRequest> prepareRequest({required OutboxEntry entry});
}

abstract class PreparedMutationHandler extends MutationHandler
    implements MutationRequestPreparer {
  @override
  Future<PreparedMutationRequest> prepareRequest({required OutboxEntry entry});
}

/// Per-feature handler invoked by `SyncService` when an outbox mutation
/// succeeds or dead-letters.
abstract class MutationHandler {
  String get operation;

  /// Called after the HTTP request returns 2xx.
  Future<void> onSuccess({
    required OutboxEntry entry,
    required Object? responseBody,
  });

  /// Called when the mutation exceeds its retry budget or fails with a
  /// non-recoverable 4xx/local error.
  Future<void> onDeadLetter({
    required OutboxEntry entry,
    required String error,
  }) async {}
}

/// Optional interface for handlers that need to record an "outcome unknown"
/// guard when a request left the client but the connection dropped before a
/// response arrived.
abstract interface class NoResponseMutationHandler {
  Future<void> onNoResponse({required OutboxEntry entry});
}

/// Optional interface for post-commit cleanup that runs only after both
/// `onSuccess` reconciliation and `markSucceeded` are durable.
abstract interface class CommittedMutationHandler {
  Future<void> onCommitted({required OutboxEntry entry});
}
