# SyncSphere — Offline-First Sync Engine & Idempotency SDK

Battle-tested offline-first mutation outbox, `Idempotency-Key` replay store, optimistic record overlay, and durable multipart upload queue extracted from **SalesSphere ERP**.

---

## Packages

| Package | Registry | Path | Description |
| --- | --- | --- | --- |
| **`@syncsphere/node-idempotency`** | npm | [`packages/node-idempotency`](./packages/node-idempotency) | Express `Idempotency-Key` middleware, SHA-256 request & file buffer fingerprinting, 60s lease CAS takeover, Prisma & InMemory stores, and JPEG/PNG magic-byte Multer upload hardening. |
| **`sync_sphere`** | pub.dev | [`packages/flutter_sync_engine`](./packages/flutter_sync_engine) | Flutter/Dart SQLite (Drift) mutation outbox, FIFO retry engine with exponential backoff, `local_<uuid>` optimistic record overlay & write coalescing, and durable multipart photo queue. |

---

## End-to-End Architecture

```text
Flutter App (sync_sphere)                               Node Backend (@syncsphere/node-idempotency)
─────────────────────────                               ───────────────────────────────────────────
1. Offline Create ("Himalayan Traders")
   ├─ Mints `local_<uuid>` + `Idempotency-Key`
   ├─ Coalesces offline edits while `attempts == 0`
   └─ Overlays onto cached list (`OfflineRecords.overlay`)

2. Offline Photo Pick (`PendingUploadQueue`)
   ├─ Atomic `.part` copy to `DurableImageStorage`
   ├─ Validates JPEG/PNG magic bytes & size cap
   └─ Queued against `local_<uuid>`

3. Connectivity Restored (`SyncScheduler` -> `SyncService.drain()`)
   ├─ POST /parties (`Idempotency-Key: <uuid>`) ──────► Reserves `IN_PROGRESS` (60s lease)
   │  (If response drops in transit, retry replays      Computes SHA-256 over method+endpoint+body+file
   │   stored 201 with `Idempotent-Replay: true`)       Stores raw status + JSON (`COMPLETED`, 7d TTL)
   ├─ Reconciles `local_<uuid>` -> `srv_party_1` (`IdRemaps`)
   └─ Dependent `PATCH` & `POST /parties/srv_party_1/images`
      automatically resolve `srv_party_1` and stream
      from `DurableImageStorage` ─────────────────────► Verifies magic bytes, checks `Idempotency-Key`,
                                                        persists upload, returns 201
```

---

## Documentation & Verification

- **[Architecture & Protocol Specification (`docs/ARCHITECTURE.md`)](./docs/ARCHITECTURE.md)** — Deep dive into the offline field-ops problem, client outbox & server idempotency state machines, complete failure-mode matrix, and the SalesSphere ERP extraction/integration guide.
- **[Pre-Publish Verification Script (`scripts/verify-all.ps1`)](./scripts/verify-all.ps1)** — Automated PowerShell verification runner executing typechecks, builds, test suites, and publish dry-runs across both packages.

---

## Morning Publish Checklist

### 0. Run the Full Pre-Publish Verification Suite

From the monorepo root, run the verification script to confirm both packages pass linting, builds, unit/E2E tests, and registry dry-runs:

```powershell
powershell -ExecutionPolicy Bypass -File C:\Users\asima\Desktop\Projects\Side-Quests\SyncSphere\scripts\verify-all.ps1
```

### 1. Publish `@syncsphere/node-idempotency` to npm

Ensure you are authenticated with npm (`npm whoami` or `npm login`), then publish the public scoped package:

```powershell
cd C:\Users\asima\Desktop\Projects\Side-Quests\SyncSphere\packages\node-idempotency
npm run build
npm test
npm publish --access public
```

### 2. Publish `sync_sphere` to pub.dev

Ensure all changes are committed to git (pub.dev warns on dirty working trees), then publish:

```powershell
cd C:\Users\asima\Desktop\Projects\Side-Quests\SyncSphere\packages\flutter_sync_engine
flutter analyze
flutter test
flutter pub publish
```
