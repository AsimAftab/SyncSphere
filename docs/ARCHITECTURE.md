# SyncSphere Architecture & Protocol Specification

SyncSphere is a full-stack offline-first synchronization and idempotency engine extracted from **SalesSphere ERP**. It pairs a Flutter/Dart client engine (`sync_sphere`) with an Express/Node.js server middleware (`@syncsphere/node-idempotency`) to guarantee exactly-once mutation semantics, optimistic `local_<uuid>` entity graphs, durable multipart photo uploads, and sanitized user-facing error reporting over unreliable mobile networks.

---

## Table of Contents

1. [The Offline Field-Ops Problem](#1-the-offline-field-ops-problem)
2. [Protocol State Machines](#2-protocol-state-machines)
   - [Client Outbox State Machine (`sync_sphere`)](#21-client-outbox-state-machine-sync_sphere)
   - [Server Idempotency State Machine (`@syncsphere/node-idempotency`)](#22-server-idempotency-state-machine-syncspherenode-idempotency)
3. [Failure-Mode Matrix](#3-failure-mode-matrix)
4. [SalesSphere ERP Extraction & Integration Guide](#4-salessphere-erp-extraction--integration-guide)
   - [Backend Mapping (`SalesSphereERP-Backend` -> `@syncsphere/node-idempotency`)](#41-backend-mapping-salessphereerp-backend---syncspherenode-idempotency)
   - [Flutter Mapping (`SalesSphereERP-App` -> `sync_sphere`)](#42-flutter-mapping-salessphereerp-app---sync_sphere)
   - [Integration Blueprint](#43-integration-blueprint)

---

## 1. The Offline Field-Ops Problem

Field sales representatives, delivery drivers, and collection agents operate in low-connectivity environments (basement warehouses, rural distribution routes, congested 2G/3G cells). Naive HTTP retry loops fail in five distinct ways:

### 1.1 Lost Responses on Flaky Networks & Duplicate Financial Mutations
A client sends `POST /collections` with a ₹25,000 payment receipt. The server commits the ledger transaction and emits `201 Created`, but the cellular radio drops the TCP connection before the response packets reach the device.
- **Without SyncSphere**: The client sees a socket timeout, retries the `POST`, and double-credits the customer's ledger.
- **With SyncSphere**: Every queued mutation mints a UUID v4 `Idempotency-Key` persisted in SQLite (`MutationOutbox`). When the retry arrives, `@syncsphere/node-idempotency` verifies the SHA-256 request fingerprint and replays the original `201 Created` body verbatim with `Idempotent-Replay: true` without re-invoking the controller.

### 1.2 `local_<uuid>` Parent-Child Dependency Chains
Field reps rarely perform isolated single-table writes while offline. A typical offline visit involves:
1. Creating a new customer (`POST /parties` -> assigned optimistic ID `local_<uuid>`).
2. Editing the customer's phone number or credit limit twice before regaining signal.
3. Capturing 2 storefront photos (`POST /parties/:id/images`) attached to `local_<uuid>`.

SyncSphere coordinates this entire lifecycle automatically:
- **Unsent Write Coalescing (`attempts == 0`)**: While the `POST /parties` entry has never left the device (`attempts == 0`), subsequent `OfflineRecords.queueUpdate()` calls rewrite the queued `POST` payload in-place via `OutboxDao.rewriteUnsentPayload`. Only one consolidated `POST` is ever transmitted.
- **Post-Attempt Dependent `PATCH` (`attempts > 0`)**: Once the `POST` has been attempted (`attempts > 0`), its payload is locked so the server's idempotency hash never diverges (`409 IDEMPOTENCY_KEY_REUSED`). Any subsequent offline edit is queued as a separate `PATCH` referencing `local_<uuid>`.
- **Dynamic Dependency Deferral (`DeferredSync` & `IdRemaps`)**: If the dependent `PATCH` or photo upload is inspected before the parent `POST` settles, `RecordSyncHandler` / `ImageUploadSyncHandler` sees an active create in `MutationOutbox` and throws `DeferredSync`. `SyncService` releases the claim with zero attempt penalty (`releaseUnsentClaim`). Once the `POST` succeeds, `RecordSyncHandler` records `local_<uuid> -> serverId` in `IdRemaps`, and dependent mutations automatically rewrite their target URLs to `/parties/<serverId>`.

### 1.3 OS Cache Eviction of Picked Photos
Mobile camera and gallery pickers (`image_picker`) return file paths inside volatile OS temporary cache directories. If a rep takes a photo offline on Saturday and syncs on Monday morning, Android or iOS may have purged the temporary file, causing the delayed upload to fail with `FileSystemException`.
- **With SyncSphere**: `DurableImageStorage.store()` immediately streams picked photos into `<ApplicationSupportDirectory>/feature_images/` using an atomic `.part` temporary write + rename, verifying non-zero byte length, byte cap (`5 MB` default), file extension, and leading JPEG (`FF D8 FF`) or PNG (`89 50 4E 47 0D 0A 1A 0A`) magic bytes both before copying and before every upload attempt.

### 1.4 Developer Jargon Leaking into Localized UIs
When a mutation dead-letters, displaying `DioException [bad response]: status code of 400` or `Invalid cuid cm8x9q2... in organizationId` confuses field staff and breaks localized UIs.
- **With SyncSphere**: Raw diagnostics are preserved in `MutationOutbox.lastError` for engineering telemetry, while UI state receives a structured, versioned `SyncFailure` JSON envelope (`{"v":1,"kind":"rejected","code":"...","msg":"...","status":400}`). `humanServerMessage()` and `looksTechnical()` automatically strip cuids, UUIDs, camelCase/snake_case identifiers, permission keys, URLs, and raw Zod/Dio/Dart exception strings before they ever reach a banner.

---

## 2. Protocol State Machines

### 2.1 Client Outbox State Machine (`sync_sphere`)

The client outbox (`MutationOutbox` table managed by `OutboxDao` and drained by `SyncService`) enforces single-drain FIFO execution per `ownerUserId` with compare-and-set (`CAS`) claim leases.

```text
                       ┌──────────────────────────────────────┐
                       │          enqueue() / retry()         │
                       └──────────────────┬───────────────────┘
                                          ▼
         ┌────────────────────────► [ pending ] ◄────────────────────────┐
         │                           (FIFO ready)                        │
         │                                │                              │
         │ releaseUnsentClaim()           │ markInFlight(claimedAt)      │ markFailed()
         │ (attempts = MAX(attempts-1,0)) │ (CAS: status == pending,     │ (status = pending,
         │  - OfflineException            │  attempts = attempts + 1,    │  nextAttemptAt =
         │  - Mid-flight socket drop      │  inFlightAt = claimedAt)     │  now + 4s * 2^(n-1))
         │  - DeferredSync                ▼                              │
         └───────────────────────── [ inFlight ] ────────────────────────┘
                                     │    │    │
            ┌────────────────────────┘    │    └────────────────────────┐
            │                             │                             │
            │ Crash / OS kill             │ 2xx Response                │ Permanent 4xx /
            │ (inFlightAt <= now - 5m)    │ + handler.onSuccess()       │ PermanentSyncFailure /
            ▼                             ▼                             │ FormatException /
  expiredClaims() +               [ succeeded ]                         │ attempts >= 6
  onNoResponse() +                (inFlightAt = NULL,                   ▼
  requeueExpiredClaim()            onCommitted() hook)           [ deadLetter ]
  (status = pending)                                             (inFlightAt = NULL,
                                                                  handler.onDeadLetter())
```

#### Key Client State Transitions & Invariants

| Operation | SQL / DAO Transition | Attempt Counter Effect | Lease / Timing Invariant |
| --- | --- | --- | --- |
| **`markInFlight`** | `pending` -> `inFlight` | `attempts = attempts + 1` | Stamps `in_flight_at = claimedAt` via atomic `WHERE id = ? AND status = 'pending'`. |
| **`releaseUnsentClaim`** | `inFlight` -> `pending` | `attempts = MAX(attempts - 1, 0)` | Undoes the attempt increment when no HTTP response was received or when waiting on a parent `local_<uuid>` (`DeferredSync`). Defers for `30s` (`kDefaultTransportRetryDelay`). |
| **`requeueExpiredClaim`** | `inFlight` -> `pending` | Unchanged (`attempts` kept) | Triggered by `recoverExpiredClaims()` when `in_flight_at <= now - 5m` (`kDefaultClaimLease`). Invokes `NoResponseMutationHandler.onNoResponse` first. |
| **`markFailed`** | `inFlight` -> `pending` (scheduled backoff) | Unchanged (already incremented on claim) | Sets `last_error`, clears `in_flight_at`, and schedules `next_attempt_at = now + 4s * 2^(attempt - 1)` (4s, 8s, 16s, 32s, 64s). |
| **`markSucceeded`** | `inFlight` -> `succeeded` | Unchanged | Verified via `WHERE id = ? AND status = 'inFlight' AND in_flight_at = claimedAt`. Runs `CommittedMutationHandler.onCommitted` after commit. |
| **`markDeadLetter`** | `inFlight` -> `deadLetter` | Unchanged | Terminal state after `maxAttempts` (`6`) or non-retryable `4xx` / `PermanentSyncFailure`. Invokes `handler.onDeadLetter` with encoded `SyncFailure`. |

---

### 2.2 Server Idempotency State Machine (`@syncsphere/node-idempotency`)

Every protected route scopes keys to the 5-tuple `(organizationId, userId, method, endpoint, key)` and computes a deterministic SHA-256 `requestHash` over `{ method, endpoint, params, query, body, file, files }` (including `sha256(req.file.buffer)`).

```text
Incoming Request with `Idempotency-Key`
  │
  ├─► Validate key (1..200 chars) ──► Invalid? ──► 400 IDEMPOTENCY_KEY_INVALID
  │
  ├─► Resolve scope (organizationId, userId) + compute SHA-256 requestHash
  │
  ├─► store.create(status: IN_PROGRESS, expiresAt: now + 7d)
  │     │
  │     ├─► [Created] ──────────────────────────────────────────┐
  │     │                                                       │
  │     ├─► [Store Outage: P1001/P2021/etc.]                    │
  │     │     └─► Log error & FAIL-OPEN (run controller)        │
  │     │                                                       │
  │     └─► [Unique Violation P2002] ──► store.findUnique()     │
  │           │                                                 │
  │           ├─► Missing or `expiresAt <= now` (Lazy Eviction) │
  │           │     └─► store.release() + store.create() ───────┤
  │           │                                                 │
  │           ├─► `existing.requestHash !== requestHash`        │
  │           │     └─► 409 IDEMPOTENCY_KEY_REUSED              │
  │           │                                                 │
  │           ├─► `existing.status === 'COMPLETED'`             │
  │           │     └─► Replay stored status & body             │
  │           │         with `Idempotent-Replay: true`          │
  │           │                                                 │
  │           └─► `existing.status === 'IN_PROGRESS'`           │
  │                 ├─► Lease active (`now - updatedAt <= 60s`) │
  │                 │     └─► 409 IDEMPOTENCY_REQUEST_IN_PROGRESS
  │                 └─► Lease expired (`now - updatedAt > 60s`) │
  │                       └─► CAS `store.takeOverLease(updatedAt)`
  │                             ├─► Lost CAS race ──► 409 IDEMPOTENCY_REQUEST_IN_PROGRESS
  │                             └─► Won CAS race ───────────────┤
  │                                                             ▼
  └─────────────────────────────────────────────► Execute Route Controller
                                                        │
                        ┌───────────────────────────────┼───────────────────────────────┐
                        │                               │                               │
                        ▼                               ▼                               ▼
           2xx / 3xx & body <= 64 KB       Client socket aborted (`close`      status >= 400 or
           `store.markCompleted()`         before `writableEnded`)             body > 64 KB
           (status = COMPLETED, 7d TTL)    `store.release()`                   `store.release()`
```

#### Middleware Ordering Requirement
Mount `idempotency({ endpoint })` as the **last middleware before the controller**:
1. **After Authentication / Tenant Resolution**: So `resolveScope(req)` extracts the authenticated `{ organizationId, userId }`.
2. **After `imageUpload` / `documentUpload` (`multer`)**: So `req.body` and `req.file.buffer` are populated for SHA-256 fingerprinting and magic-byte validation happens before reserving a key, while idempotent replays short-circuit *before* the controller uploads to external object storage (Cloudinary/S3).
3. **After `responseEnvelope`**: So the `res.json` interceptor installed by `createIdempotencyMiddleware` captures the raw controller payload before `responseEnvelope` wraps it in `{ success: true, data }`.

---

## 3. Failure-Mode Matrix

The table below maps every transport, protocol, validation, and process-crash scenario to the exact coordinated behavior across `@syncsphere/node-idempotency` and `sync_sphere`.

| Failure Scenario | Trigger / Condition | Server Behavior (`@syncsphere/node-idempotency`) | Client Behavior (`sync_sphere`) | Final Recovery Outcome |
| --- | --- | --- | --- | --- |
| **Pre-flight Offline** | Device has no connectivity or throws `OfflineException` before socket write. | Request never reaches server; no `IdempotencyRecord` created. | Caught in `SyncService._processOne`. Calls `releaseUnsentClaim` (`attempts = MAX(attempts - 1, 0)`, `deferUntil = now + 30s`). Does **not** call `onNoResponse`. Stops drain loop. | Retries cleanly with `attempts == 0` when `SyncScheduler` detects connectivity restoration. |
| **Mid-flight Socket Drop** | Request bytes sent; TCP socket drops or times out before HTTP response headers arrive. | If controller finishes, transitions to `COMPLETED` (7d TTL). If client disconnect aborts response stream (`!res.writableEnded`), calls `store.release()`. | `_isNoResponseTransportFailure` is true and error is not `OfflineException`. Invokes `NoResponseMutationHandler.onNoResponse`, then `releaseUnsentClaim` (+30s deferral) and pauses drain. | Next drain sends identical `Idempotency-Key`; server either replays stored `201` (`Idempotent-Replay: true`) or executes freshly if released. |
| **Concurrent Duplicate (`409 IDEMPOTENCY_REQUEST_IN_PROGRESS`)** | Client retries while the first attempt is still executing within its 60-second lease (`now - updatedAt <= 60_000`). | Rejects second request with `409` and `code: 'IDEMPOTENCY_REQUEST_IN_PROGRESS'`. First request continues undisturbed. | `SyncService` explicitly recognizes `409` + `IDEMPOTENCY_REQUEST_IN_PROGRESS` as retryable (`isRetryableInProgress`), **not** a permanent 4xx. Calls `markFailed` with exponential backoff (`4s * 2^(attempt-1)`). | Next retry after backoff hits the now-`COMPLETED` record and receives the replayed response. |
| **Payload Tampering / Key Reuse (`409 IDEMPOTENCY_KEY_REUSED`)** | Same `(organizationId, userId, method, endpoint, key)` sent with a mutated JSON body or different file SHA-256. | Detects `existing.requestHash !== requestHash` and throws `409` with `code: 'IDEMPOTENCY_KEY_REUSED'`. | Treated as a non-retryable client `4xx`. Immediately transitions row to `deadLetter` via `markDeadLetter` and invokes `handler.onDeadLetter` with `SyncFailureKind.conflict`. | Mutation is quarantined in `deadLetter`; user sees sanitized conflict banner while subsequent outbox entries continue draining. |
| **Upload Validation Errors (`413` / `415` / `400`)** | File > `maxBytes` (`413 UPLOAD_FILE_TOO_LARGE`), magic-byte mismatch (`415 UPLOAD_CONTENT_MISMATCH`), HEIC upload (`415 UPLOAD_HEIC_UNSUPPORTED`), or wrong field (`400 UPLOAD_UNEXPECTED_FIELD`). | `imageUpload` / `documentUpload` rejects the multipart stream *before* `idempotency` middleware runs, so no `IdempotencyRecord` is allocated. `syncSphereErrorHandler` serializes `{ success: false, error: { code, message, status, details } }`. | Pre-validated locally by `DurableImageStorage`; if rejected by server (`400`/`413`/`415`), `SyncService` immediately marks `deadLetter` and `ImageUploadSyncHandler` stores the encoded `SyncFailure` on `PendingUploads.error`. | User can inspect the failed slot in UI and replace or retry the photo via `PendingUploadQueue.retry()`. |
| **Rate Limit or Maintenance (`429` / `503` with `Retry-After`)** | API gateway or server returns `429 Too Many Requests`, `408 Request Timeout`, or `503 Service Unavailable` (optionally with a `Retry-After` header). | If rejected before controller completes (`status >= 400`), `captureAndPersist` calls `store.release(recordId)` on response finish so the key is not locked. | `SyncService` exempts `408` and `429` from client-4xx dead-lettering and treats all `5xx` (`503`) as retryable. Honors numeric `Retry-After` headers when larger than computed exponential backoff (`4s * 2^(attempt-1)`, max 6 attempts) via `markFailed`. | Automatically drains once rate limit window or maintenance clears. |
| **Upstream Storage Failure (`502 Bad Gateway`)** | Multer parses file and `idempotency` reserves `IN_PROGRESS`, but downstream Cloudinary/S3 upload fails with `502`. | Controller responds with `502`. Because `res.statusCode >= 400`, `persist()` calls `store.release(recordId)` immediately instead of caching the failure. | `SyncService` classifies `502` as `SyncFailureKind.server` and schedules exponential backoff via `markFailed` while keeping the durable image in `DurableImageStorage`. | Retry rebuilds fresh `FormData` from `DurableImageStorage` with the same `Idempotency-Key` and succeeds cleanly. |
| **App Crash / OS Kill Mid-Drain** | OS terminates Flutter process after `markInFlight` stamped `in_flight_at`, before response handling finished. | Server either completed the request (`COMPLETED`, cached for 7d) or released the key if the socket broke mid-stream. | On next app launch or scheduler tick, `SyncService.recoverExpiredClaims()` finds `inFlight` rows where `in_flight_at <= now - 5m`, runs `onNoResponse()`, and calls `requeueExpiredClaim()` (`status = pending`). | Requeued entry replays its original `Idempotency-Key` and reconciles the server response without duplicating records. |
| **Server Crash Mid-Handler** | Node worker crashes (OOM / SIGKILL) after creating `IN_PROGRESS` row, before `markCompleted` or `release` runs. | Row remains `IN_PROGRESS` in database until `now - updatedAt > 60_000` (`LEASE_MS`). | Client sees socket drop (`releaseUnsentClaim` + 30s delay) or `409 IDEMPOTENCY_REQUEST_IN_PROGRESS` (exponential backoff). | Once 60s lease expires, the next client retry executes atomic CAS `store.takeOverLease(expectedUpdatedAt)` and re-runs the handler safely. |
| **Idempotency Store Outage** | Database table missing or unreachable (`P1001`, `P1002`, `P1008`, `P1017`, `P2021`, `P2022`). | `store.isInfrastructureFailure(err)` returns `true`. Middleware logs `Idempotency store unavailable — proceeding without replay protection` and calls `next()` (fail-open). | Client receives normal `200`/`201` response from controller and marks outbox entry `succeeded`. | Field operations continue uninterrupted during transient idempotency store incidents. |

---

## 4. SalesSphere ERP Extraction & Integration Guide

SyncSphere was extracted directly from the production **SalesSphere ERP** codebase (`SalesSphereERP-Backend` and `SalesSphereERP-App`) to decouple generic offline-first sync infrastructure from ERP domain modules (Parties, Collections, Orders, Expense Claims, Attendance, Tour Plans, and Purchase Invoices).

### 4.1 Backend Mapping (`SalesSphereERP-Backend` -> `@syncsphere/node-idempotency`)

| `SalesSphereERP-Backend` Source | `@syncsphere/node-idempotency` Module | Role & Extraction Notes |
| --- | --- | --- |
| `prisma/schema.prisma` (`model IdempotencyRecord`, `enum IdempotencyStatus`) | `prisma/idempotency.prisma` | Identical schema (`@@unique([organizationId, userId, method, endpoint, key])`, `@@index([expiresAt])`). |
| `src/middleware/idempotency.middleware.ts` | `src/middleware.ts` (`createIdempotencyMiddleware`), `src/fingerprint.ts` (`fingerprintRequest`, `stableStringify`) | Decoupled from global `prisma` singleton and `req.user` via `IdempotencyStore` interface and configurable `resolveScope`. |
| `src/jobs/idempotencyPruner.ts` | `src/pruner.ts` (`startIdempotencyPruner`) | Periodic `deleteMany({ where: { expiresAt: { lt: now } } })` timer with `.unref()` support. |
| `src/middleware/upload.middleware.ts` | `src/upload-hardening.ts` (`imageUpload`, `documentUpload`, `sniffFileType`, `verifySignature`, `mapMulterError`) | Preserves `AsyncLocalStorage` across `busboy` streams via `AsyncResource.bind`, detects JPEG/PNG/PDF/HEIC magic bytes, and maps `MulterError` to `413`/`400`/`415`. |
| `src/middleware/response.middleware.ts` & `error.middleware.ts` | `src/upload-hardening.ts` (`responseEnvelope`, `syncSphereErrorHandler`) | Wraps `2xx` payloads in `{ success: true, data }` and formats `SyncSphereHttpError` into `{ success: false, error }`. |

### 4.2 Flutter Mapping (`SalesSphereERP-App` -> `sync_sphere`)

| `SalesSphereERP-App` Source | `sync_sphere` Module | Role & Extraction Notes |
| --- | --- | --- |
| `lib/core/database/tables/mutation_outbox_table.dart` & `outbox_dao.dart` | `lib/src/db/tables/mutation_outbox_table.dart` & `lib/src/db/daos/outbox_dao.dart` | Configurable `strictOwnerPrefixes` (e.g. `{'purchaseInvoice.'}`) replaces hardcoded ERP operation checks. |
| `lib/core/database/tables/pending_uploads_table.dart` & `pending_uploads_dao.dart` | `lib/src/db/tables/pending_uploads_table.dart` & `lib/src/db/daos/pending_uploads_dao.dart` | Houses `PendingUploads`, `IdRemaps`, and `kLocalIdPrefix` (`local_`). |
| `lib/core/database/tables/lookup_cache_table.dart` & `sync_state_table.dart` | `lib/src/db/tables/lookup_cache_table.dart` & `lib/src/db/tables/sync_state_table.dart` | Key-value JSON cache for offline record lists and per-resource `lastSyncedAt` watermarks. |
| `lib/core/sync/sync_service.dart` & `mutation_handler.dart` | `lib/src/core/sync_service.dart` & `lib/src/core/mutation_handler.dart` | FIFO drain engine, `PreparedMutationHandler`, `NoResponseMutationHandler`, `CommittedMutationHandler`, `DeferredSync`, and `PermanentSyncFailure`. |
| `lib/core/sync/sync_scheduler.dart` & `sync_center.dart` | `lib/src/core/sync_scheduler.dart` & `lib/src/core/sync_center.dart` | Riverpod `Notifier<SyncStatus>` watching `Connectivity`, outbox streams, 30s ticker, and `OfflineRefresher` orchestration. |
| `lib/core/sync/offline_records.dart` & `record_sync_handler.dart` | `lib/src/records/offline_records.dart` & `lib/src/records/record_sync_handler.dart` | Generic `local_<uuid>` create/update/patch queueing, write coalescing, `overlay<T>`, reverse geocoding hook, and `IdRemaps` reconciliation. |
| `lib/core/storage/durable_image_storage.dart`, `pending_uploads.dart`, `image_upload_sync_handler.dart` | `lib/src/uploads/durable_image_storage.dart`, `pending_uploads.dart`, `image_upload_sync_handler.dart` | Atomic `.part` image persistence, magic-byte validation, slot cancellation, and multipart `FormData` upload draining. |
| `lib/core/sync/sync_failure.dart` & `server_message_filter.dart` | `lib/src/core/sync_failure.dart` & `lib/src/core/server_message_filter.dart` | Structured `v: 1` failure serialization and developer-jargon filtering (`humanServerMessage`). |

### 4.3 Integration Blueprint

#### Step 1: Wire `SalesSphereERP-Backend` with `@syncsphere/node-idempotency`

```ts
import { Prisma } from '@prisma/client';
import {
  createIdempotencyMiddleware,
  PrismaIdempotencyStore,
  imageUpload,
  startIdempotencyPruner,
  syncSphereErrorHandler,
} from '@syncsphere/node-idempotency';
import { prisma } from './config/database.js';
import { logger } from './config/logger.js';

const idempotencyStore = new PrismaIdempotencyStore(prisma.idempotencyRecord, {
  dbNull: Prisma.DbNull,
});

export const idempotency = createIdempotencyMiddleware({
  store: idempotencyStore,
  logger,
  resolveScope: (req) =>
    req.user
      ? { organizationId: req.user.organizationId, userId: req.user.id }
      : null,
});

startIdempotencyPruner({ store: idempotencyStore, logger });

// Mount on ERP routes (after auth + multer, before controller):
router.post(
  '/parties',
  authenticate,
  idempotency({ endpoint: 'parties.create' }),
  partiesController.create
);

router.post(
  '/parties/:id/images',
  authenticate,
  imageUpload({ field: 'image', maxBytes: 5 * 1024 * 1024 }),
  idempotency({ endpoint: 'parties.uploadImage' }),
  partiesController.uploadImage
);

app.use(syncSphereErrorHandler);
```

#### Step 2: Wire `SalesSphereERP-App` with `sync_sphere`

```dart
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sync_sphere/sync_sphere.dart';

final syncDatabaseProvider = Provider<SyncDatabase>((ref) {
  final db = SyncDatabase.memory(); // Or NativeDatabase.createInBackground(file)
  ref.onDispose(db.close);
  return db;
});

final partiesOfflineRecordsProvider = Provider<OfflineRecords>((ref) {
  final db = ref.watch(syncDatabaseProvider);
  return OfflineRecords(
    cache: db.lookupCacheDao,
    outbox: db.outboxDao,
    ids: db.pendingUploadsDao,
    listKey: 'parties:list',
    createOperation: 'parties.create',
    updateOperation: 'parties.update',
    currentOwnerUserId: () => ref.read(currentOwnerUserIdProvider),
  );
});
```
