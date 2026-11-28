# `sync_sphere`

Offline-first mutation outbox, `Idempotency-Key` retry engine, optimistic `local_<uuid>` record overlay, write coalescing, and durable multipart upload queue for Flutter (`Drift` + `Dio` + `Riverpod`).

Pairs seamlessly with [`@syncsphere/node-idempotency`](https://github.com/AsimAftab/SyncSphere/tree/main/packages/node-idempotency) on the backend.

---

## Features

- **SQLite / Drift Outbox (`MutationOutbox` & `OutboxDao`)**:
  - Tracks `pending`, `inFlight`, `succeeded`, `failed`, and `deadLetter` mutations per `ownerUserId`.
  - Compare-and-set (`CAS`) claim leases (`markInFlight`), 5-minute crash recovery (`expiredClaims` + `requeueExpiredClaim`), zero-penalty deferral (`releaseUnsentClaim` with `MAX(attempts - 1, 0)`), and manual dead-letter recovery (`retryDeadLetter` & `retryAllDeadLetters`).
- **Resilient FIFO Drain (`SyncService`)**:
  - Single-drain concurrency lock, exponential backoff (`4s * 2^(attempt-1)`, max 6 attempts) with optional `jitterFactor`, `Retry-After` header support on `429`/`503`, and automatic `Idempotency-Key` header stamping.
  - Distinguishes pre-flight `OfflineException` from ambiguous mid-flight socket drops (`NoResponseMutationHandler.onNoResponse`).
  - Automatically backs off and retries `409 IDEMPOTENCY_REQUEST_IN_PROGRESS`, `408`, `429`, and `5xx`, while immediately dead-lettering non-recoverable `4xx` errors.
- **Optimistic Records & Write Coalescing (`OfflineRecords` & `RecordSyncHandler`)**:
  - Creates records offline under `local_<uuid>`.
  - Coalesces offline updates and patches into unsent creates (`attempts == 0`) so only a single final request is sent.
  - Once a create has been attempted (`attempts > 0`), queues edits as a dependent `PATCH` that waits (`DeferredSync`) until the create lands and resolves `local_<uuid>` -> `serverId` via `IdRemaps`.
  - `overlay<T>` merges cached server rows with pending creates, updates, and patches for instant UI rendering.
- **Durable Multipart Upload Queue (`DurableImageStorage`, `PendingUploadQueue`, `ImageUploadSyncHandler`)**:
  - Copies picked images out of volatile OS cache directories into application support storage via atomic `.part` writes.
  - Validates JPEG (`FF D8 FF`) and PNG magic bytes and byte size caps before queuing and before sending.
  - Automatically cancels superseded unsent slot uploads and resolves `local_<uuid>` entity IDs at upload time.
- **User-Safe Error Encoding (`SyncFailure` & `humanServerMessage`)**:
  - Keeps raw developer diagnostics in `MutationOutbox.lastError` while persisting structured `SyncFailure` JSON (`v: 1`) for UI banners, automatically stripping cuids, UUIDs, camelCase/snake_case identifiers, and raw Dio/Zod/Dart exception text.

---

## Quick Start

```dart
import 'package:dio/dio.dart';
import 'package:sync_sphere_sdk/sync_sphere_sdk.dart';

Future<void> main() async {
  final db = SyncDatabase.memory();
  final dio = Dio(BaseOptions(baseUrl: 'https://api.example.com'));

  final parties = OfflineRecords(
    cache: db.lookupCacheDao,
    outbox: db.outboxDao,
    ids: db.pendingUploadsDao,
    listKey: 'parties:list',
    createOperation: 'parties.create',
    updateOperation: 'parties.update',
    currentOwnerUserId: () => 'user-1',
  );

  final createHandler = RecordSyncHandler(
    operation: 'parties.create',
    records: parties,
    ids: db.pendingUploadsDao,
    outbox: db.outboxDao,
    updateEndpoint: (serverId) => '/parties/$serverId',
    serverRow: (body) => body is Map<String, dynamic> ? body : null,
    onSettled: () {},
  );

  final syncService = SyncService(
    dio: dio,
    outbox: db.outboxDao,
    handlers: <String, MutationHandler>{
      'parties.create': createHandler,
    },
    currentOwnerUserId: () => 'user-1',
  );

  // Queue an offline create (mints `local_<uuid>`)
  final localId = await parties.queueCreate(
    endpoint: '/parties',
    body: <String, dynamic>{'name': 'Himalayan Traders'},
  );

  // Coalesce an offline edit into the unsent create
  await parties.queueUpdate(
    id: localId,
    endpoint: '/parties/$localId',
    body: <String, dynamic>{'name': 'Himalayan Traders Pvt. Ltd.'},
  );

  // Drain when online
  await syncService.drain();
}
```
