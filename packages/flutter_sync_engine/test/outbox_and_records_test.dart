import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:sync_sphere_sdk/sync_sphere_sdk.dart';

void main() {
  late SyncDatabase db;
  late OfflineRecords records;

  setUp(() {
    db = SyncDatabase.memory();
    records = OfflineRecords(
      cache: db.lookupCacheDao,
      outbox: db.outboxDao,
      ids: db.pendingUploadsDao,
      listKey: 'parties:list',
      createOperation: 'parties.create',
      updateOperation: 'parties.update',
      patchOperations: const <String>['parties.status'],
      currentOwnerUserId: () => 'user-1',
    );
  });

  tearDown(() async {
    await db.close();
  });

  group('OutboxDao & OfflineRecords', () {
    test('coalesces updates into unsent creates and overlays optimistic records', () async {
      await records.replaceAll(<Map<String, dynamic>>[
        <String, dynamic>{'id': 'srv-1', 'name': 'Existing Party', 'status': 'ACTIVE'},
      ]);

      // 1. Queue an offline create
      final localId = await records.queueCreate(
        endpoint: '/parties',
        body: <String, dynamic>{'name': 'Draft Shop', 'status': 'NEW'},
        idempotencyKey: 'create-key-1',
      );
      expect(isLocalId(localId), isTrue);

      // 2. Edit the unsent offline create -> coalesces in-place (still 1 outbox row)
      await records.queueUpdate(
        id: localId,
        endpoint: '/parties/$localId',
        body: <String, dynamic>{'name': 'Renamed Shop', 'status': 'NEW'},
      );

      final batchBeforeSend = await db.outboxDao.nextBatch(ownerUserId: 'user-1');
      expect(batchBeforeSend, hasLength(1));
      expect(batchBeforeSend.first.operation, 'parties.create');

      // 3. Overlay shows the coalesced offline create + existing server record
      final baseRows = await records.rows() ?? <Map<String, dynamic>>[];
      final overlaid = await records.overlay<Map<String, dynamic>>(
        baseRows,
        idOf: (r) => r['id'] as String,
        fromBody: (id, body, base) => <String, dynamic>{
          ...?base,
          ...body,
          'id': id,
        },
        applyPatch: (base, patch) => <String, dynamic>{...base, ...patch},
      );

      expect(overlaid, hasLength(2));
      expect(overlaid.first['id'], localId);
      expect(overlaid.first['name'], 'Renamed Shop');

      // 4. Once markInFlight is called (attempts == 1), rewriteQueuedCreate returns false
      // and a new queueUpdate appends a separate PATCH entry!
      final claimedAt = DateTime.now();
      final claimed = await db.outboxDao.markInFlight(
        batchBeforeSend.first.id,
        ownerUserId: 'user-1',
        claimedAt: claimedAt,
      );
      expect(claimed, isTrue);

      final canRewrite = await records.rewriteQueuedCreate(
        localId,
        <String, dynamic>{'name': 'Too Late'},
      );
      expect(canRewrite, isFalse);

      await records.queueUpdate(
        id: localId,
        endpoint: '/parties/$localId',
        body: <String, dynamic>{'name': 'Post-Flight Edit', 'status': 'NEW'},
      );

      final active = await records.pending();
      expect(active, hasLength(2));
      expect(active[0].isCreate, isTrue);
      expect(active[1].isCreate, isFalse);
      expect(active[1].body['name'], 'Post-Flight Edit');
    });

    test('releases unsent claims without burning attempts and recovers expired leases', () async {
      final id = await db.outboxDao.enqueue(
        MutationOutboxCompanion.insert(
          operation: 'collections.create',
          method: 'POST',
          endpoint: '/collections',
          payloadJson: const Value('{"amount":100}'),
          idempotencyKey: 'k-1',
          ownerUserId: const Value('user-1'),
        ),
      );

      final t0 = DateTime.utc(2026, 11, 28, 10);
      expect(
        await db.outboxDao.markInFlight(id, ownerUserId: 'user-1', claimedAt: t0),
        isTrue,
      );

      // Release unsent claim -> attempts reverts from 1 back to 0
      expect(
        await db.outboxDao.releaseUnsentClaim(
          id,
          claimedAt: t0,
          deferUntil: t0,
          ownerUserId: 'user-1',
        ),
        isTrue,
      );

      final rowsAfterRelease = await db.outboxDao.nextBatch(
        ownerUserId: 'user-1',
        now: t0,
      );
      expect(rowsAfterRelease.single.attempts, 0);

      // Claim again and simulate crash past 5-minute lease
      expect(
        await db.outboxDao.markInFlight(id, ownerUserId: 'user-1', claimedAt: t0),
        isTrue,
      );
      final expired = await db.outboxDao.expiredClaims(
        lease: const Duration(minutes: 5),
        ownerUserId: 'user-1',
        now: t0.add(const Duration(minutes: 6)),
      );
      expect(expired, hasLength(1));

      expect(
        await db.outboxDao.requeueExpiredClaim(
          expired.single,
          retryAt: t0.add(const Duration(minutes: 6)),
          ownerUserId: 'user-1',
        ),
        isTrue,
      );
    });

    test('discardUnsentCreate removes unsent create+edits and throws once in-flight', () async {
      final localId = await records.queueCreate(
        endpoint: '/parties',
        body: <String, dynamic>{'name': 'Temp Draft'},
      );
      await records.queuePatch(
        operation: 'parties.status',
        id: localId,
        endpoint: '/parties/$localId/status',
        body: <String, dynamic>{'status': 'VIP'},
      );

      await records.discardUnsentCreate(localId);
      expect(await records.pending(), isEmpty);

      // Now create another and mark it in-flight -> discardUnsentCreate throws
      final localId2 = await records.queueCreate(
        endpoint: '/parties',
        body: <String, dynamic>{'name': 'Sending Draft'},
      );
      final batch = await db.outboxDao.nextBatch(ownerUserId: 'user-1');
      await db.outboxDao.markInFlight(batch.single.id, ownerUserId: 'user-1');

      await expectLater(
        () => records.discardUnsentCreate(localId2),
        throwsA(isA<QueuedWriteAlreadySendingException>()),
      );
    });

    test('enforces multi-user isolation and resets dead-letter rows via retryDeadLetter / retryAllDeadLetters', () async {
      final t0 = DateTime.utc(2026, 11, 28, 14);
      final userA1 = await db.outboxDao.enqueue(
        MutationOutboxCompanion.insert(
          operation: 'orders.create',
          method: 'POST',
          endpoint: '/orders',
          payloadJson: const Value('{"total":50}'),
          idempotencyKey: 'ua-1',
          ownerUserId: const Value('user-a'),
          createdAt: Value(t0),
          nextAttemptAt: Value(t0),
        ),
      );
      final userA2 = await db.outboxDao.enqueue(
        MutationOutboxCompanion.insert(
          operation: 'orders.create',
          method: 'POST',
          endpoint: '/orders',
          payloadJson: const Value('{"total":75}'),
          idempotencyKey: 'ua-2',
          ownerUserId: const Value('user-a'),
          createdAt: Value(t0),
          nextAttemptAt: Value(t0),
        ),
      );
      final userB1 = await db.outboxDao.enqueue(
        MutationOutboxCompanion.insert(
          operation: 'orders.create',
          method: 'POST',
          endpoint: '/orders',
          payloadJson: const Value('{"total":99}'),
          idempotencyKey: 'ub-1',
          ownerUserId: const Value('user-b'),
          createdAt: Value(t0),
          nextAttemptAt: Value(t0),
        ),
      );

      // Multi-user isolation: user-b only sees user-b rows, not user-a rows
      final batchForB = await db.outboxDao.nextBatch(
        ownerUserId: 'user-b',
        now: t0,
      );
      expect(batchForB.map((e) => e.id), <int>[userB1]);

      // Claim and dead-letter both user-a rows and user-b row
      await db.outboxDao.markInFlight(userA1, ownerUserId: 'user-a', claimedAt: t0);
      await db.outboxDao.markDeadLetter(userA1, '422 invalid', claimedAt: t0);
      await db.outboxDao.markInFlight(userA2, ownerUserId: 'user-a', claimedAt: t0);
      await db.outboxDao.markDeadLetter(userA2, '422 invalid', claimedAt: t0);
      await db.outboxDao.markInFlight(userB1, ownerUserId: 'user-b', claimedAt: t0);
      await db.outboxDao.markDeadLetter(userB1, '422 invalid', claimedAt: t0);

      // user-b cannot retry user-a's dead-letter row
      expect(
        await db.outboxDao.retryDeadLetter(
          userA1,
          now: t0,
          ownerUserId: 'user-b',
        ),
        isFalse,
      );

      // retryDeadLetter resets userA1 back to pending with attempts = 0
      final t1 = t0.add(const Duration(minutes: 5));
      expect(
        await db.outboxDao.retryDeadLetter(
          userA1,
          now: t1,
          ownerUserId: 'user-a',
        ),
        isTrue,
      );
      final afterSingleRetry = await db.outboxDao.nextBatch(
        ownerUserId: 'user-a',
        now: t1,
      );
      expect(afterSingleRetry, hasLength(1));
      expect(afterSingleRetry.single.id, userA1);
      expect(afterSingleRetry.single.attempts, 0);
      expect(afterSingleRetry.single.lastError, isNull);
      expect(afterSingleRetry.single.inFlightAt, isNull);

      // retryAllDeadLetters for user-a resets remaining dead-letter row (userA2) without touching userB1
      final resetCount = await db.outboxDao.retryAllDeadLetters(
        now: t1,
        ownerUserId: 'user-a',
      );
      expect(resetCount, 1);

      final allUserAPending = await db.outboxDao.nextBatch(
        ownerUserId: 'user-a',
        now: t1,
      );
      expect(allUserAPending.map((e) => e.id), <int>[userA1, userA2]);
      expect(
        await db.outboxDao.nextBatch(ownerUserId: 'user-b', now: t1),
        isEmpty,
      );
    });
  });
}
