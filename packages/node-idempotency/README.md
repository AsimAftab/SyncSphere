# `@syncsphere/node-idempotency`

Production-grade Express `Idempotency-Key` replay middleware, SHA-256 request & multipart file buffer fingerprinting, 60-second lease recovery with optimistic compare-and-set (CAS), fail-open store degradation, and magic-byte multipart upload hardening.

Designed as the server-side counterpart to the Flutter [`sync_sphere`](../flutter_sync_engine) offline-first sync engine.

---

## Features

- **Exact Replay Semantics**: First request reserves an `IN_PROGRESS` row, runs the controller, and persists the raw status code and JSON payload. Retries with the same `Idempotency-Key` return the stored status and body verbatim with `Idempotent-Replay: true` without re-running the handler (including `204 No Content` responses).
- **Deterministic Request & File Fingerprinting**: Hashes `method`, logical `endpoint`, `params`, `query`, `body` (key-order independent), and `sha256(req.file.buffer)` so reusing an `Idempotency-Key` with a modified body or different photo is rejected with `409 IDEMPOTENCY_KEY_REUSED`.
- **Per-Tenant & Per-User Isolation**: Keys are scoped to `(organizationId, userId, method, endpoint, key)` — two users never collide or replay each other's responses.
- **Crash-Safe Lease Takeover**: Concurrent duplicate requests within the 60s lease receive `409 IDEMPOTENCY_REQUEST_IN_PROGRESS` (which `sync_sphere` automatically backs off and retries). If a worker crashes mid-request and the lease expires, the next retry atomically takes over the reservation via compare-and-set on `updatedAt`.
- **Retry-Safe Failure Release**: Client hangups mid-response, `>= 400` responses (e.g. `502 UPLOAD_FAILED`), and oversized payloads (`> 64 KB`) release the reservation immediately so transient failures are never pinned for the 7-day TTL.
- **Fail-Open Infrastructure Degradation**: If the database/store is unreachable (`P1001`, `P2021`, etc.), the middleware logs the error and executes the controller normally instead of turning every mobile write into a `500`.
- **Multipart Upload Hardening**: `imageUpload` and `documentUpload` verify leading magic bytes (JPEG `FF D8 FF`, PNG 8-byte header, PDF `%PDF-`, and explicit `415 UPLOAD_HEIC_UNSUPPORTED` detection), preserve `AsyncLocalStorage` across `busboy` stream callbacks via `AsyncResource.bind`, and map `MulterError` (`LIMIT_FILE_SIZE` -> `413`, `LIMIT_UNEXPECTED_FILE` -> `400`) to stable machine-readable error codes.

---

## Installation

```bash
npm install @syncsphere/node-idempotency
```

---

## Quick Start (Express + Prisma)

Copy the model from [`prisma/idempotency.prisma`](./prisma/idempotency.prisma) into your `schema.prisma`, then wire the middleware:

```ts
import express from 'express';
import {
  createIdempotencyMiddleware,
  PrismaIdempotencyStore,
  imageUpload,
  responseEnvelope,
  syncSphereErrorHandler,
  startIdempotencyPruner,
} from '@syncsphere/node-idempotency';
import { prisma } from './db/client.js';

const app = express();
app.use(express.json());
app.use(responseEnvelope);

const store = new PrismaIdempotencyStore(prisma.idempotencyRecord);
const idempotency = createIdempotencyMiddleware({
  store,
  resolveScope: (req) => ({
    organizationId: req.auth?.organizationId ?? '',
    userId: req.auth?.userId ?? '',
  }),
});

// Periodically prune expired replay keys (default TTL: 7 days)
startIdempotencyPruner({ store, intervalMs: 60 * 60 * 1000 });

app.post(
  '/collections',
  idempotency({ endpoint: 'collections.create' }),
  async (req, res) => {
    const created = await createCollection(req.body);
    res.status(201).json(created);
  }
);

app.post(
  '/collections/:id/images',
  imageUpload({ field: 'image', maxBytes: 5 * 1024 * 1024 }),
  idempotency({ endpoint: 'collections.uploadImage' }),
  async (req, res) => {
    const uploaded = await uploadToCdn(req.params.id, req.file!);
    res.status(201).json(uploaded);
  }
);

app.use(syncSphereErrorHandler);
```

---

## Storage Adapters

`@syncsphere/node-idempotency` ships with three built-in `IdempotencyStore` implementations:

| Adapter | Use Case | Expiration Strategy |
| --- | --- | --- |
| `PrismaIdempotencyStore` | PostgreSQL / MySQL / SQLite via Prisma (`prisma.idempotencyRecord`) | Background sweep via `startIdempotencyPruner` + lazy eviction on collision |
| `RedisIdempotencyStore` | Distributed multi-node deployments using `ioredis` or `node-redis` | Native Redis `PX` millisecond TTL expiration (`pruneExpired` is a no-op) |
| `InMemoryIdempotencyStore` | Single-process servers, local development, and unit tests | On-demand `pruneExpired` + lazy eviction on collision |

### Using `RedisIdempotencyStore`

`RedisIdempotencyStore` uses a minimal duck-typed `RedisClientLike` interface (`get`, `set`, `del`) so it works out of the box with `ioredis` or `node-redis` without adding runtime dependencies:

```ts
import Redis from 'ioredis';
import {
  createIdempotencyMiddleware,
  RedisIdempotencyStore,
} from '@syncsphere/node-idempotency';

const redis = new Redis(process.env.REDIS_URL!);
const store = new RedisIdempotencyStore(redis, {
  keyPrefix: 'syncsphere:idemp:', // default
});

const idempotency = createIdempotencyMiddleware({ store });
```

If Redis is temporarily unreachable (`ECONNREFUSED`, `NR_CLOSED`, `MaxRetriesPerRequestError`), `RedisIdempotencyStore` reports an infrastructure failure and the middleware fails open so client mutations are not blocked.

---

## Error Codes

| Code | HTTP Status | Meaning |
| --- | --- | --- |
| `IDEMPOTENCY_KEY_INVALID` | `400` | Header is blank or exceeds `maxKeyLength` (200 chars). |
| `IDEMPOTENCY_KEY_REUSED` | `409` | Same key sent with a different body or file SHA-256. |
| `IDEMPOTENCY_REQUEST_IN_PROGRESS` | `409` | First attempt is still executing within its active lease. |
| `UPLOAD_FILE_TOO_LARGE` | `413` | File exceeded `maxBytes`. |
| `UPLOAD_UNEXPECTED_FIELD` | `400` | Multipart field name does not match expected `field`. |
| `UPLOAD_CONTENT_MISMATCH` | `415` | File magic bytes do not match declared `Content-Type`. |
| `UPLOAD_HEIC_UNSUPPORTED` | `415` | HEIC/HEIF image uploaded where JPEG/PNG is required. |
