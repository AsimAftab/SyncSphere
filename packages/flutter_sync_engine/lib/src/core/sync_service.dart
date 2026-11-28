import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';

import 'package:sync_sphere_sdk/src/core/mutation_handler.dart';
import 'package:sync_sphere_sdk/src/core/server_message_filter.dart';
import 'package:sync_sphere_sdk/src/core/sync_exceptions.dart';
import 'package:sync_sphere_sdk/src/core/sync_failure.dart';
import 'package:sync_sphere_sdk/src/core/sync_logger.dart';
import 'package:sync_sphere_sdk/src/core/sync_status.dart';
import 'package:sync_sphere_sdk/src/db/daos/outbox_dao.dart';
import 'package:sync_sphere_sdk/src/db/sync_database.dart';

const int kDefaultMaxAttempts = 6;
const Duration kDefaultBaseBackoff = Duration(seconds: 4);
const Duration kDefaultClaimLease = Duration(minutes: 5);
const Duration kDefaultTransportRetryDelay = Duration(seconds: 30);

/// Drains the `MutationOutbox`, dispatching each pending mutation to the
/// backend via [Dio] and reconciling the response back into local tables
/// through registered [MutationHandler]s.
class SyncService {
  SyncService({
    required Dio dio,
    required OutboxDao outbox,
    required Map<String, MutationHandler> handlers,
    SyncLogger logger = const NoopSyncLogger(),
    String? Function()? currentOwnerUserId,
    DateTime Function()? clock,
    int maxAttempts = kDefaultMaxAttempts,
    Duration baseBackoff = kDefaultBaseBackoff,
    Duration claimLease = kDefaultClaimLease,
    Duration transportRetryDelay = kDefaultTransportRetryDelay,
    double jitterFactor = 0.0,
    Random? random,
  })  : assert(jitterFactor >= 0.0, 'jitterFactor must be non-negative'),
        _dio = dio,
        _outbox = outbox,
        _logger = logger,
        _handlers = handlers,
        _currentOwnerUserId = currentOwnerUserId ?? _legacyOwner,
        _clock = clock ?? DateTime.now,
        _maxAttempts = maxAttempts,
        _baseBackoff = baseBackoff,
        _claimLease = claimLease,
        _transportRetryDelay = transportRetryDelay,
        _jitterFactor = jitterFactor,
        _random = random ?? Random();

  final Dio _dio;
  final OutboxDao _outbox;
  final SyncLogger _logger;
  final Map<String, MutationHandler> _handlers;
  final String? Function() _currentOwnerUserId;
  final DateTime Function() _clock;
  final int _maxAttempts;
  final Duration _baseBackoff;
  final Duration _claimLease;
  final Duration _transportRetryDelay;
  final double _jitterFactor;
  final Random _random;

  bool _draining = false;

  /// Drains the outbox FIFO until empty or first non-recoverable transport
  /// error. Safe to call concurrently — only one drain runs at a time.
  Future<SyncStatus> drain() async {
    if (_draining) {
      return SyncStatus.idle(pending: await _pendingCount());
    }
    _draining = true;
    try {
      await recoverExpiredClaims();
      var processed = 0;
      while (true) {
        final batch = await _outbox.nextBatch(
          ownerUserId: _currentOwnerUserId(),
          now: _clock(),
        );
        if (batch.isEmpty) break;
        for (final entry in batch) {
          final shouldContinue = await _processOne(entry);
          if (!shouldContinue) {
            return SyncStatus.idle(pending: await _pendingCount());
          }
          processed++;
        }
      }

      _logger.info('Sync drain completed', data: <String, Object?>{
        'processed': processed,
      });
      return SyncStatus.idle(
        pending: await _pendingCount(),
        lastSyncedAt: _clock(),
      );
    } on Object catch (e, st) {
      _logger.error('Sync drain failed', error: e, stackTrace: st);
      return SyncStatus.error(
        const SyncFailure(kind: SyncFailureKind.local).encode(),
        pending: await _pendingCount(),
      );
    } finally {
      _draining = false;
    }
  }

  /// Makes work abandoned by a crashed process eligible for another drain.
  Future<int> recoverExpiredClaims() async {
    final ownerUserId = _currentOwnerUserId();
    final now = _clock();
    final expired = await _outbox.expiredClaims(
      ownerUserId: ownerUserId,
      lease: _claimLease,
      now: now,
    );
    var recovered = 0;
    for (final entry in expired) {
      final handler = _handlers[entry.operation];
      if (handler case final NoResponseMutationHandler noResponseHandler) {
        await noResponseHandler.onNoResponse(entry: entry);
      }
      final requeued = await _outbox.requeueExpiredClaim(
        entry,
        ownerUserId: ownerUserId,
        retryAt: now,
      );
      if (requeued) recovered++;
    }
    return recovered;
  }

  Future<bool> _processOne(OutboxEntry entry) async {
    final ownerUserId = _currentOwnerUserId();
    final claimedAt = _clock();
    final claimed = await _outbox.markInFlight(
      entry.id,
      ownerUserId: ownerUserId,
      claimedAt: claimedAt,
    );
    if (!claimed) return true;
    final handler = _handlers[entry.operation];
    if (handler == null) {
      await _outbox.markDeadLetter(
        entry.id,
        'No handler registered for ${entry.operation}',
        claimedAt: claimedAt,
      );
      _logger.error(
        'Outbox entry dead-lettered (no handler registered)',
        data: <String, Object?>{'id': entry.id, 'op': entry.operation},
      );
      return true;
    }
    try {
      final preparer = handler is PreparedMutationHandler ? handler : null;
      late final PreparedMutationRequest request;
      try {
        request = preparer != null
            ? await preparer.prepareRequest(entry: entry)
            : PreparedMutationRequest.json(entry);
      } on DeferredSync catch (e) {
        await _outbox.releaseUnsentClaim(
          entry.id,
          claimedAt: claimedAt,
          deferUntil: _clock().add(_transportRetryDelay),
          ownerUserId: ownerUserId,
        );
        _logger.debug(
          'Outbox entry deferred',
          data: <String, Object?>{
            'id': entry.id,
            'op': entry.operation,
            'reason': e.reason,
          },
        );
        return true;
      } on PermanentSyncFailure catch (e, st) {
        final deadLettered = await _outbox.markDeadLetter(
          entry.id,
          e.message,
          claimedAt: claimedAt,
        );
        if (deadLettered) {
          await handler.onDeadLetter(
            entry: entry,
            error: SyncFailure(
              kind: SyncFailureKind.local,
              serverMessage: humanServerMessage(e.message),
            ).encode(),
          );
        }
        _logger.warn(
          'Outbox entry dead-lettered (permanent local failure)',
          error: e.cause ?? e,
          stackTrace: st,
          data: <String, Object?>{'id': entry.id, 'op': entry.operation},
        );
        return true;
      } on Object catch (e, st) {
        final diagnostic = e.toString();
        _logger.error(
          'Outbox request preparation failed',
          error: e,
          stackTrace: st,
          data: <String, Object?>{'id': entry.id, 'op': entry.operation},
        );
        await _retryOrDeadLetter(
          entry,
          diagnostic,
          handler,
          claimedAt: claimedAt,
          deadLetterReason: 'preparation max attempts',
          failure: const SyncFailure(kind: SyncFailureKind.local).encode(),
        );
        return true;
      }

      if (!_canProcess(entry, _currentOwnerUserId())) {
        await _outbox.releaseUnsentClaim(
          entry.id,
          claimedAt: claimedAt,
          deferUntil: _clock().add(_transportRetryDelay),
          ownerUserId: ownerUserId,
        );
        return true;
      }

      final response = await _dio.request<dynamic>(
        request.endpoint ?? entry.endpoint,
        data: request.data,
        options: request.options,
      );
      try {
        await handler.onSuccess(entry: entry, responseBody: response.data);
      } on PermanentSyncFailure catch (e, st) {
        await _deadLetterReconciliation(
          entry: entry,
          handler: handler,
          diagnostic: e.message,
          failure: const SyncFailure(kind: SyncFailureKind.local).encode(),
          error: e.cause ?? e,
          stackTrace: st,
          claimedAt: claimedAt,
        );
        return true;
      } on FormatException catch (e, st) {
        await _deadLetterReconciliation(
          entry: entry,
          handler: handler,
          diagnostic: e.toString(),
          failure: const SyncFailure(kind: SyncFailureKind.local).encode(),
          error: e,
          stackTrace: st,
          claimedAt: claimedAt,
        );
        return true;
      }
      final committed = await _outbox.markSucceeded(
        entry.id,
        claimedAt: claimedAt,
      );
      if (handler case final CommittedMutationHandler committedHandler) {
        if (committed) {
          try {
            await committedHandler.onCommitted(entry: entry);
          } on Object catch (error, stackTrace) {
            _logger.warn(
              'Post-commit mutation cleanup deferred',
              error: error,
              stackTrace: stackTrace,
              data: <String, Object?>{'id': entry.id, 'op': entry.operation},
            );
          }
        }
      }
    } on DioException catch (e) {
      if (_isNoResponseTransportFailure(e)) {
        if (e.error is! OfflineException) {
          if (handler case final NoResponseMutationHandler noResponseHandler) {
            await noResponseHandler.onNoResponse(entry: entry);
          }
        }
        await _outbox.releaseUnsentClaim(
          entry.id,
          claimedAt: claimedAt,
          deferUntil: _clock().add(_transportRetryDelay),
          ownerUserId: ownerUserId,
        );
        _logger.info(
          'Sync paused after a no-response transport failure',
          data: <String, Object?>{'id': entry.id, 'op': entry.operation},
        );
        return false;
      }
      final status = e.response?.statusCode;
      final isClientError = status != null && status >= 400 && status < 500;
      final errorCode = extractBackendErrorCode(e);
      final diagnostic = e.message ?? e.toString();
      final failure = SyncFailure(
        kind: SyncFailure.kindForStatus(status),
        code: errorCode,
        serverMessage: humanServerMessage(extractBackendErrorMessage(e)),
        status: status,
      ).encode();

      // Note: 409 IDEMPOTENCY_REQUEST_IN_PROGRESS means the first request is
      // still executing on the server, so it is retryable with backoff rather
      // than a permanent client error! All other 4xx (except 408/429) dead-letter.
      final isRetryableInProgress = status == 409 &&
          errorCode == 'IDEMPOTENCY_REQUEST_IN_PROGRESS';

      if (isClientError &&
          status != 408 &&
          status != 429 &&
          !isRetryableInProgress) {
        final deadLettered = await _outbox.markDeadLetter(
          entry.id,
          diagnostic,
          claimedAt: claimedAt,
        );
        if (deadLettered) {
          await handler.onDeadLetter(entry: entry, error: failure);
        }
        _logger.warn(
          'Outbox entry dead-lettered (client error)',
          data: <String, Object?>{
            'id': entry.id,
            'op': entry.operation,
            'status': status,
          },
        );
        return true;
      }

      await _retryOrDeadLetter(
        entry,
        diagnostic,
        handler,
        claimedAt: claimedAt,
        deadLetterReason: 'max attempts',
        failure: failure,
        retryAfter: _parseRetryAfter(e),
      );
    } on Object catch (e, st) {
      _logger.error(
        'Outbox entry failed unexpectedly',
        error: e,
        stackTrace: st,
        data: <String, Object?>{'id': entry.id, 'op': entry.operation},
      );
      await _retryOrDeadLetter(
        entry,
        e.toString(),
        handler,
        claimedAt: claimedAt,
        deadLetterReason: 'reconciliation max attempts',
        failure: const SyncFailure(kind: SyncFailureKind.local).encode(),
      );
    }
    return true;
  }

  Future<int> _pendingCount() async {
    return _outbox.watchPendingCount(ownerUserId: _currentOwnerUserId()).first;
  }

  Future<void> _retryOrDeadLetter(
    OutboxEntry entry,
    String diagnostic,
    MutationHandler? handler, {
    required DateTime claimedAt,
    required String deadLetterReason,
    required String failure,
    Duration? retryAfter,
  }) async {
    final attempt = entry.attempts + 1;
    if (attempt >= _maxAttempts) {
      final deadLettered = await _outbox.markDeadLetter(
        entry.id,
        diagnostic,
        claimedAt: claimedAt,
      );
      if (deadLettered) {
        await handler?.onDeadLetter(entry: entry, error: failure);
      }
      _logger.warn(
        'Outbox entry dead-lettered ($deadLetterReason)',
        data: <String, Object?>{'id': entry.id, 'attempts': attempt},
      );
      return;
    }

    var backoff = _baseBackoff * pow(2, attempt - 1).toInt();
    if (retryAfter != null && retryAfter > backoff) {
      backoff = retryAfter;
    }
    if (_jitterFactor > 0) {
      final jitterMs =
          (backoff.inMilliseconds * _jitterFactor * _random.nextDouble())
              .round();
      backoff += Duration(milliseconds: jitterMs);
    }
    await _outbox.markFailed(
      entry.id,
      diagnostic,
      _clock().add(backoff),
      claimedAt: claimedAt,
    );
  }

  static Duration? _parseRetryAfter(DioException error) {
    final status = error.response?.statusCode;
    if (status != 429 && status != 503) return null;
    final raw = error.response?.headers.value('retry-after');
    if (raw == null) return null;
    final seconds = int.tryParse(raw.trim());
    if (seconds == null || seconds <= 0) return null;
    return Duration(seconds: seconds);
  }

  Future<void> _deadLetterReconciliation({
    required OutboxEntry entry,
    required MutationHandler handler,
    required String diagnostic,
    required String failure,
    required Object error,
    required StackTrace stackTrace,
    required DateTime claimedAt,
  }) async {
    final deadLettered = await _outbox.markDeadLetter(
      entry.id,
      diagnostic,
      claimedAt: claimedAt,
    );
    if (deadLettered) {
      await handler.onDeadLetter(entry: entry, error: failure);
    }
    _logger.warn(
      'Outbox entry dead-lettered (invalid reconciliation response)',
      error: error,
      stackTrace: stackTrace,
      data: <String, Object?>{'id': entry.id, 'op': entry.operation},
    );
  }

  static bool _canProcess(OutboxEntry entry, String? currentOwnerUserId) {
    final entryOwner = entry.ownerUserId;
    return entryOwner == null || entryOwner == currentOwnerUserId;
  }

  static bool _isNoResponseTransportFailure(DioException error) {
    if (error.response != null) return false;
    if (error.error is OfflineException || error.error is NetworkException) {
      return true;
    }
    return switch (error.type) {
      DioExceptionType.connectionError ||
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout =>
        true,
      _ => false,
    };
  }

  static String? _legacyOwner() => null;
}
