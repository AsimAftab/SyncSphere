// Mocktail verification callbacks require closure syntax.
// ignore_for_file: unnecessary_lambdas

import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sync_sphere_sdk/sync_sphere_sdk.dart';

class _MockConnectivity extends Mock implements Connectivity {}

class _MockSyncService extends Mock implements SyncService {}

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.responder);

  final Future<ResponseBody> Function(RequestOptions options) responder;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      responder(options);

  @override
  void close({bool force = false}) {}
}

class _TestHandler extends PreparedMutationHandler
    implements NoResponseMutationHandler, CommittedMutationHandler {
  _TestHandler(this.operation, {this.onPrepare});

  @override
  final String operation;
  final Future<PreparedMutationRequest> Function(OutboxEntry entry)? onPrepare;

  int successCount = 0;
  int deadLetterCount = 0;
  int noResponseCount = 0;
  int committedCount = 0;
  String? lastDeadLetterError;

  @override
  Future<PreparedMutationRequest> prepareRequest({
    required OutboxEntry entry,
  }) async {
    if (onPrepare != null) return onPrepare!(entry);
    return PreparedMutationRequest.json(entry);
  }

  @override
  Future<void> onSuccess({
    required OutboxEntry entry,
    required Object? responseBody,
  }) async {
    successCount++;
  }

  @override
  Future<void> onDeadLetter({
    required OutboxEntry entry,
    required String error,
  }) async {
    deadLetterCount++;
    lastDeadLetterError = error;
  }

  @override
  Future<void> onNoResponse({required OutboxEntry entry}) async {
    noResponseCount++;
  }

  @override
  Future<void> onCommitted({required OutboxEntry entry}) async {
    committedCount++;
  }
}

void main() {
  group('SyncService & SyncScheduler', () {
    late SyncDatabase db;

    setUp(() {
      db = SyncDatabase.memory();
    });

    tearDown(() async {
      await db.close();
    });

    test('handles DeferredSync without spending attempts, retries 409 IN_PROGRESS, and dead-letters 422', () async {
      var now = DateTime.utc(2026, 11, 28, 12);
      var deferFirst = true;
      var return409InProgress = true;

      final dio = Dio(BaseOptions(baseUrl: 'https://api.example.com'))
        ..httpClientAdapter = _FakeAdapter((options) async {
        if (options.path == '/items/retryable') {
          if (return409InProgress) {
            return ResponseBody.fromString(
              jsonEncode(<String, Object?>{
                'success': false,
                'error': <String, Object?>{
                  'code': 'IDEMPOTENCY_REQUEST_IN_PROGRESS',
                  'message': 'An identical request is already being processed',
                  'status': 409,
                },
              }),
              409,
              headers: <String, List<String>>{
                Headers.contentTypeHeader: <String>[Headers.jsonContentType],
              },
            );
          }
          return ResponseBody.fromString(
            jsonEncode(<String, Object?>{'id': 'srv-1'}),
            201,
            headers: <String, List<String>>{
              Headers.contentTypeHeader: <String>[Headers.jsonContentType],
            },
          );
        }

        // 422 non-recoverable client error
        return ResponseBody.fromString(
          jsonEncode(<String, Object?>{
            'success': false,
            'error': <String, Object?>{
              'code': 'STOCK_INSUFFICIENT',
              'message': 'Not enough stock for item.',
              'status': 422,
            },
          }),
          422,
          headers: <String, List<String>>{
            Headers.contentTypeHeader: <String>[Headers.jsonContentType],
          },
        );
      });

      final retryableHandler = _TestHandler(
        'items.create',
        onPrepare: (entry) async {
          if (deferFirst) throw const DeferredSync('waiting for prerequisite');
          return PreparedMutationRequest.json(entry);
        },
      );
      final rejectedHandler = _TestHandler('items.reject');

      final service = SyncService(
        dio: dio,
        outbox: db.outboxDao,
        handlers: <String, MutationHandler>{
          'items.create': retryableHandler,
          'items.reject': rejectedHandler,
        },
        clock: () => now,
      );

      final id1 = await db.outboxDao.enqueue(
        MutationOutboxCompanion.insert(
          operation: 'items.create',
          method: 'POST',
          endpoint: '/items/retryable',
          payloadJson: const Value('{"name":"A"}'),
          idempotencyKey: 'k-retry',
          createdAt: Value(now),
          nextAttemptAt: Value(now),
        ),
      );

      await db.outboxDao.enqueue(
        MutationOutboxCompanion.insert(
          operation: 'items.reject',
          method: 'POST',
          endpoint: '/items/reject',
          payloadJson: const Value('{"name":"B"}'),
          idempotencyKey: 'k-reject',
          createdAt: Value(now),
          nextAttemptAt: Value(now),
        ),
      );

      // Drain 1: items.create is deferred (0 attempts spent), items.reject dead-letters on 422
      await service.drain();
      expect(rejectedHandler.deadLetterCount, 1);
      final decodedFailure = SyncFailure.decode(
        rejectedHandler.lastDeadLetterError,
      );
      expect(decodedFailure.kind, SyncFailureKind.rejected);
      expect(decodedFailure.code, 'STOCK_INSUFFICIENT');

      // Advance clock past transportRetryDelay (30s) and lift deferral
      now = now.add(const Duration(seconds: 35));
      deferFirst = false;

      // Drain 2: items.create hits 409 IDEMPOTENCY_REQUEST_IN_PROGRESS -> backs off rather than dead-lettering!
      await service.drain();
      expect(retryableHandler.deadLetterCount, 0);
      expect(retryableHandler.successCount, 0);

      // Advance clock past 4s backoff and allow 201 response
      now = now.add(const Duration(seconds: 10));
      return409InProgress = false;

      await service.drain();
      expect(retryableHandler.successCount, 1);
      expect(retryableHandler.committedCount, 1);
      expect(id1, greaterThan(0));
    });

    test('SyncScheduler skips drain while offline and drains when connectivity is restored', () async {
      final connectivity = _MockConnectivity();
      final syncService = _MockSyncService();
      final changes = StreamController<List<ConnectivityResult>>.broadcast();
      var current = <ConnectivityResult>[ConnectivityResult.none];

      when(() => connectivity.checkConnectivity())
          .thenAnswer((_) async => current);
      when(() => connectivity.onConnectivityChanged)
          .thenAnswer((_) => changes.stream);
      when(() => syncService.drain())
          .thenAnswer((_) async => const SyncStatus.idle());
      when(() => syncService.recoverExpiredClaims()).thenAnswer((_) async => 0);

      final container = ProviderContainer(
        overrides: [
          connectivityProvider.overrideWithValue(connectivity),
          outboxDaoProvider.overrideWithValue(db.outboxDao),
          syncServiceProvider.overrideWithValue(syncService),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await changes.close();
      });

      container.read(syncSchedulerProvider);
      await pumpEventQueue(times: 5);
      verify(() => syncService.recoverExpiredClaims()).called(1);
      verifyNever(() => syncService.drain());

      current = <ConnectivityResult>[ConnectivityResult.wifi];
      changes.add(current);
      await pumpEventQueue(times: 5);

      verify(() => syncService.drain()).called(1);
    });

    test('honours numeric Retry-After header on 429 when larger than computed exponential backoff', () async {
      var now = DateTime.utc(2026, 11, 28, 15);
      var rateLimited = true;

      final dio = Dio(BaseOptions(baseUrl: 'https://api.example.com'))
        ..httpClientAdapter = _FakeAdapter((options) async {
          if (rateLimited) {
            return ResponseBody.fromString(
              jsonEncode(<String, Object?>{
                'error': <String, Object?>{
                  'code': 'RATE_LIMITED',
                  'message': 'Too many requests',
                },
              }),
              429,
              headers: <String, List<String>>{
                Headers.contentTypeHeader: <String>[Headers.jsonContentType],
                'retry-after': <String>['120'],
              },
            );
          }
          return ResponseBody.fromString(
            jsonEncode(<String, Object?>{'id': 'srv-429'}),
            200,
            headers: <String, List<String>>{
              Headers.contentTypeHeader: <String>[Headers.jsonContentType],
            },
          );
        });

      final handler = _TestHandler('items.rate_limited');
      final service = SyncService(
        dio: dio,
        outbox: db.outboxDao,
        handlers: <String, MutationHandler>{'items.rate_limited': handler},
        clock: () => now,
        jitterFactor: 0.25,
      );

      await db.outboxDao.enqueue(
        MutationOutboxCompanion.insert(
          operation: 'items.rate_limited',
          method: 'POST',
          endpoint: '/items/rate-limited',
          payloadJson: const Value('{"qty":1}'),
          idempotencyKey: 'k-429',
          createdAt: Value(now),
          nextAttemptAt: Value(now),
        ),
      );

      // First drain hits 429 with Retry-After: 120 (base backoff would be 4s)
      await service.drain();
      expect(handler.successCount, 0);
      expect(handler.deadLetterCount, 0);

      // At +30s (past 4s base backoff, but before 120s Retry-After), entry is still waiting
      now = now.add(const Duration(seconds: 30));
      rateLimited = false;
      await service.drain();
      expect(handler.successCount, 0);

      // At +155s total (past 120s Retry-After + up to 25% jitter = 150s max), entry succeeds
      now = now.add(const Duration(seconds: 125));
      await service.drain();
      expect(handler.successCount, 1);
    });

    test('calls NoResponseMutationHandler.onNoResponse on receiveTimeout but not on pre-flight OfflineException', () async {
      final now = DateTime.utc(2026, 11, 28, 16);
      var isOnline = false;

      final dio = Dio(BaseOptions(baseUrl: 'https://api.example.com'))
        ..interceptors.add(
          OfflineGuardInterceptor(isConnected: () async => isOnline),
        )
        ..httpClientAdapter = _FakeAdapter((options) async {
          throw DioException.receiveTimeout(
            timeout: const Duration(seconds: 10),
            requestOptions: options,
          );
        });

      final handler = _TestHandler('invoices.create');
      final service = SyncService(
        dio: dio,
        outbox: db.outboxDao,
        handlers: <String, MutationHandler>{'invoices.create': handler},
        clock: () => now,
      );

      final id = await db.outboxDao.enqueue(
        MutationOutboxCompanion.insert(
          operation: 'invoices.create',
          method: 'POST',
          endpoint: '/invoices',
          payloadJson: const Value('{"amount":500}'),
          idempotencyKey: 'k-no-resp',
          createdAt: Value(now),
          nextAttemptAt: Value(now),
        ),
      );

      // 1. Pre-flight OfflineGuardInterceptor rejects with OfflineException:
      //    no bytes left the device, so onNoResponse MUST NOT be called and attempts stay 0.
      await service.drain();
      expect(handler.noResponseCount, 0);

      // Reset nextAttemptAt so we can immediately test mid-flight receiveTimeout
      await db.outboxDao.markFailed(id, '', now);

      // 2. Device is online, but socket drops mid-flight with receiveTimeout:
      //    server outcome is ambiguous, so onNoResponse MUST be called.
      isOnline = true;
      await service.drain();
      expect(handler.noResponseCount, 1);
    });
  });
}
