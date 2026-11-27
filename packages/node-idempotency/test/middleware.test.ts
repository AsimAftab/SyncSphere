import { beforeEach, describe, expect, it, vi } from 'vitest';
import express, { type Express, type RequestHandler } from 'express';
import request from 'supertest';
import {
  createIdempotencyMiddleware,
  IDEMPOTENCY_ERROR_CODES,
  IDEMPOTENT_REPLAY_HEADER,
  InMemoryIdempotencyStore,
  LEASE_MS,
  PrismaIdempotencyStore,
  pruneExpiredIdempotencyRecords,
  RedisIdempotencyStore,
  responseEnvelope,
  syncSphereErrorHandler,
  type RedisClientLike,
} from '../src/index.js';

describe('idempotency middleware (InMemory & Prisma stores)', () => {
  let store: InMemoryIdempotencyStore;
  let currentNow: Date;

  beforeEach(() => {
    store = new InMemoryIdempotencyStore();
    currentNow = new Date('2026-11-28T00:00:00.000Z');
  });

  function buildApp(
    handler: RequestHandler,
    opts?: {
      scope?: { organizationId: string; userId: string } | null;
      maxStoredBodyBytes?: number;
    }
  ): { app: Express; calls: () => number } {
    let handlerCalls = 0;
    const app = express();
    app.use(express.json());
    app.use(responseEnvelope);

    const scope =
      opts && 'scope' in opts
        ? opts.scope
        : { organizationId: 'org-1', userId: 'user-1' };

    const idempotency = createIdempotencyMiddleware({
      store,
      resolveScope: () => scope,
      clock: () => currentNow,
      maxStoredBodyBytes: opts?.maxStoredBodyBytes,
    });

    app.post(
      '/collections',
      idempotency({ endpoint: 'collections.create' }),
      (req, res, next) => {
        handlerCalls += 1;
        handler(req, res, next);
      }
    );

    app.delete(
      '/collections/:id/images/:slot',
      idempotency({ endpoint: 'collections.deleteImage' }),
      (req, res, next) => {
        handlerCalls += 1;
        handler(req, res, next);
      }
    );

    app.use(syncSphereErrorHandler);
    return { app, calls: () => handlerCalls };
  }

  it('passes through when Idempotency-Key header is omitted', async () => {
    const { app, calls } = buildApp((_req, res) => {
      res.status(201).json({ id: 'col-1' });
    });

    const res1 = await request(app).post('/collections').send({ amount: 100 });
    const res2 = await request(app).post('/collections').send({ amount: 100 });

    expect(res1.status).toBe(201);
    expect(res2.status).toBe(201);
    expect(calls()).toBe(2);
    expect(store.size).toBe(0);
  });

  it('rejects blank or over-long keys with 400 IDEMPOTENCY_KEY_INVALID', async () => {
    const { app, calls } = buildApp((_req, res) => {
      res.status(201).json({ id: 'col-1' });
    });

    const blank = await request(app)
      .post('/collections')
      .set('Idempotency-Key', '   ')
      .send({ amount: 100 });
    expect(blank.status).toBe(400);
    expect(blank.body.error.code).toBe(IDEMPOTENCY_ERROR_CODES.INVALID);

    const tooLong = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'k'.repeat(201))
      .send({ amount: 100 });
    expect(tooLong.status).toBe(400);
    expect(tooLong.body.error.code).toBe(IDEMPOTENCY_ERROR_CODES.INVALID);
    expect(calls()).toBe(0);
  });

  it('reserves, executes handler once, and replays exact status + payload on retry', async () => {
    const { app, calls } = buildApp((_req, res) => {
      res.status(201).json({ id: 'col-1', amount: 250 });
    });

    const first = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'key-1')
      .send({ amount: 250 });

    expect(first.status).toBe(201);
    expect(first.headers[IDEMPOTENT_REPLAY_HEADER.toLowerCase()]).toBeUndefined();
    expect(first.body).toEqual({
      success: true,
      data: { id: 'col-1', amount: 250 },
    });
    expect(calls()).toBe(1);

    const replay = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'key-1')
      .send({ amount: 250 });

    expect(replay.status).toBe(201);
    expect(replay.headers[IDEMPOTENT_REPLAY_HEADER.toLowerCase()]).toBe('true');
    expect(replay.body).toEqual({
      success: true,
      data: { id: 'col-1', amount: 250 },
    });
    expect(calls()).toBe(1);
  });

  it('replays 204 No Content without emitting a JSON null body', async () => {
    const { app, calls } = buildApp((_req, res) => {
      res.status(204).end();
    });

    const first = await request(app)
      .delete('/collections/c1/images/1')
      .set('Idempotency-Key', 'del-1');
    expect(first.status).toBe(204);
    expect(first.text).toBe('');

    const replay = await request(app)
      .delete('/collections/c1/images/1')
      .set('Idempotency-Key', 'del-1');
    expect(replay.status).toBe(204);
    expect(replay.headers[IDEMPOTENT_REPLAY_HEADER.toLowerCase()]).toBe('true');
    expect(replay.text).toBe('');
    expect(calls()).toBe(1);
  });

  it('rejects key reuse with a mutated payload with 409 IDEMPOTENCY_KEY_REUSED', async () => {
    const { app, calls } = buildApp((_req, res) => {
      res.status(201).json({ id: 'col-1' });
    });

    await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'key-reuse')
      .send({ amount: 100 });

    const mutated = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'key-reuse')
      .send({ amount: 999 });

    expect(mutated.status).toBe(409);
    expect(mutated.body.error.code).toBe(IDEMPOTENCY_ERROR_CODES.REUSED);
    expect(calls()).toBe(1);
  });

  it('returns 409 IDEMPOTENCY_REQUEST_IN_PROGRESS during an active lease and takes over after lease expiry', async () => {
    const { app, calls } = buildApp((_req, res) => {
      res.status(201).json({ id: 'col-recovered' });
    });

    // Seed an IN_PROGRESS record directly
    const dummyReq = {
      method: 'POST',
      params: {},
      query: {},
      body: { amount: 100 },
    } as unknown as express.Request;
    const { fingerprintRequest } = await import('../src/fingerprint.js');
    const requestHash = fingerprintRequest(dummyReq, 'collections.create');

    await store.create({
      organizationId: 'org-1',
      userId: 'user-1',
      method: 'POST',
      endpoint: 'collections.create',
      key: 'stuck-key',
      requestHash,
      status: 'IN_PROGRESS',
      expiresAt: new Date(currentNow.getTime() + 3600_000),
      now: currentNow,
    });

    // Within 60s lease -> 409 IN_PROGRESS
    const inFlight = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'stuck-key')
      .send({ amount: 100 });
    expect(inFlight.status).toBe(409);
    expect(inFlight.body.error.code).toBe(IDEMPOTENCY_ERROR_CODES.IN_PROGRESS);
    expect(calls()).toBe(0);

    // Advance clock past LEASE_MS -> takes over lease and completes
    currentNow = new Date(currentNow.getTime() + LEASE_MS + 5_000);
    const recovered = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'stuck-key')
      .send({ amount: 100 });
    expect(recovered.status).toBe(201);
    expect(recovered.body.data).toEqual({ id: 'col-recovered' });
    expect(calls()).toBe(1);
  });

  it('releases reservation when handler returns >= 400 so transient 502s remain retryable', async () => {
    let shouldFail = true;
    const { app, calls } = buildApp((_req, res) => {
      if (shouldFail) {
        res.status(502).json({
          success: false,
          error: { message: 'Upstream upload failed', code: 'UPLOAD_FAILED', status: 502 },
        });
        return;
      }
      res.status(201).json({ id: 'col-after-retry' });
    });

    const failedAttempt = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'retry-key')
      .send({ amount: 100 });
    expect(failedAttempt.status).toBe(502);
    expect(store.size).toBe(0);

    shouldFail = false;
    const secondAttempt = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'retry-key')
      .send({ amount: 100 });
    expect(secondAttempt.status).toBe(201);
    expect(secondAttempt.body.data).toEqual({ id: 'col-after-retry' });
    expect(calls()).toBe(2);
  });

  it('releases reservation when response body exceeds maxStoredBodyBytes', async () => {
    const { app, calls } = buildApp(
      (_req, res) => {
        res.status(201).json({ big: 'x'.repeat(500) });
      },
      { maxStoredBodyBytes: 100 }
    );

    const res = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'oversized-key')
      .send({ amount: 10 });
    expect(res.status).toBe(201);
    expect(calls()).toBe(1);
    expect(store.size).toBe(0);
  });

  it('fails open when the backing store reports an infrastructure error', async () => {
    store.simulateInfrastructureFailure = true;
    const { app, calls } = buildApp((_req, res) => {
      res.status(201).json({ id: 'fail-open-ok' });
    });

    const res = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'infra-key')
      .send({ amount: 50 });

    expect(res.status).toBe(201);
    expect(res.body.data).toEqual({ id: 'fail-open-ok' });
    expect(calls()).toBe(1);
  });

  it('prunes expired records cleanly and supports PrismaIdempotencyStore', async () => {
    await store.create({
      organizationId: 'org-1',
      userId: 'user-1',
      method: 'POST',
      endpoint: 'collections.create',
      key: 'expired-1',
      requestHash: 'h1',
      status: 'COMPLETED',
      expiresAt: new Date(currentNow.getTime() - 1000),
    });
    expect(store.size).toBe(1);
    const pruned = await pruneExpiredIdempotencyRecords(store, currentNow);
    expect(pruned).toBe(1);
    expect(store.size).toBe(0);

    // Verify PrismaIdempotencyStore adapter contract
    const delegate = {
      create: vi.fn().mockResolvedValue({ id: 'p-1' }),
      findUnique: vi.fn().mockResolvedValue(null),
      updateMany: vi.fn().mockResolvedValue({ count: 1 }),
      update: vi.fn().mockResolvedValue({}),
      deleteMany: vi.fn().mockResolvedValue({ count: 2 }),
    };
    const prismaStore = new PrismaIdempotencyStore(delegate);
    expect(prismaStore.isUniqueViolation({ code: 'P2002' })).toBe(true);
    expect(prismaStore.isInfrastructureFailure({ code: 'P1001' })).toBe(true);
    expect(await prismaStore.pruneExpired(currentNow)).toBe(2);
  });

  it('lazily releases an expired record (expiresAt <= now) and executes freshly on reuse', async () => {
    let invocation = 0;
    const { app, calls } = buildApp((_req, res) => {
      invocation += 1;
      res.status(201).json({ id: `col-${invocation}`, attempt: invocation });
    });

    const releaseSpy = vi.spyOn(store, 'release');

    const first = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'expiring-key')
      .send({ amount: 100 });
    expect(first.status).toBe(201);
    expect(first.body.data).toEqual({ id: 'col-1', attempt: 1 });
    expect(calls()).toBe(1);

    // Advance clock past the 7-day default TTL so expiresAt <= now
    currentNow = new Date(currentNow.getTime() + 7 * 24 * 60 * 60 * 1000 + 1000);

    const freshAfterExpiry = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'expiring-key')
      .send({ amount: 999 });
    expect(freshAfterExpiry.status).toBe(201);
    expect(freshAfterExpiry.headers[IDEMPOTENT_REPLAY_HEADER.toLowerCase()]).toBeUndefined();
    expect(freshAfterExpiry.body.data).toEqual({ id: 'col-2', attempt: 2 });
    expect(calls()).toBe(2);
    expect(releaseSpy).toHaveBeenCalledTimes(1);
  });
});

describe('idempotency middleware (RedisIdempotencyStore)', () => {
  let backingMap: Map<string, string>;
  let simulateConnRefused: boolean;
  let redisClient: RedisClientLike;
  let redisStore: RedisIdempotencyStore;
  let currentNow: Date;

  beforeEach(() => {
    backingMap = new Map<string, string>();
    simulateConnRefused = false;
    currentNow = new Date('2026-11-28T00:00:00.000Z');

    const checkConnection = () => {
      if (simulateConnRefused) {
        const err = new Error('connect ECONNREFUSED 127.0.0.1:6379');
        (err as Error & { code?: string }).code = 'ECONNREFUSED';
        throw err;
      }
    };

    redisClient = {
      async get(key: string): Promise<string | null> {
        checkConnection();
        return backingMap.get(key) ?? null;
      },
      async set(key: string, value: string, ...args: unknown[]): Promise<unknown> {
        checkConnection();
        const isNx = args.includes('NX');
        if (isNx && backingMap.has(key)) {
          return null;
        }
        backingMap.set(key, value);
        return 'OK';
      },
      async del(key: string | string[]): Promise<number> {
        checkConnection();
        const keys = Array.isArray(key) ? key : [key];
        let deleted = 0;
        for (const k of keys) {
          if (backingMap.delete(k)) deleted += 1;
        }
        return deleted;
      },
    };

    redisStore = new RedisIdempotencyStore(redisClient);
  });

  function buildRedisApp(handler: RequestHandler): {
    app: Express;
    calls: () => number;
  } {
    let handlerCalls = 0;
    const app = express();
    app.use(express.json());
    app.use(responseEnvelope);

    const idempotency = createIdempotencyMiddleware({
      store: redisStore,
      resolveScope: () => ({ organizationId: 'org-redis', userId: 'user-redis' }),
      clock: () => currentNow,
    });

    app.post(
      '/collections',
      idempotency({ endpoint: 'collections.create' }),
      (req, res, next) => {
        handlerCalls += 1;
        handler(req, res, next);
      }
    );

    app.use(syncSphereErrorHandler);
    return { app, calls: () => handlerCalls };
  }

  it('reserves, persists with keyPrefix, and replays completed response from Redis', async () => {
    const { app, calls } = buildRedisApp((_req, res) => {
      res.status(201).json({ id: 'redis-col-1', amount: 420 });
    });

    const first = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'redis-key-1')
      .send({ amount: 420 });

    expect(first.status).toBe(201);
    expect(first.headers[IDEMPOTENT_REPLAY_HEADER.toLowerCase()]).toBeUndefined();
    expect(first.body).toEqual({
      success: true,
      data: { id: 'redis-col-1', amount: 420 },
    });
    expect(calls()).toBe(1);
    expect(backingMap.size).toBe(1);
    expect([...backingMap.keys()][0]?.startsWith('syncsphere:idemp:')).toBe(true);

    const replay = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'redis-key-1')
      .send({ amount: 420 });

    expect(replay.status).toBe(201);
    expect(replay.headers[IDEMPOTENT_REPLAY_HEADER.toLowerCase()]).toBe('true');
    expect(replay.body).toEqual({
      success: true,
      data: { id: 'redis-col-1', amount: 420 },
    });
    expect(calls()).toBe(1);
  });

  it('rejects key reuse with mutated payload with 409 IDEMPOTENCY_KEY_REUSED', async () => {
    const { app, calls } = buildRedisApp((_req, res) => {
      res.status(201).json({ id: 'redis-col-1' });
    });

    await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'redis-reuse')
      .send({ amount: 100 });

    const mutated = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'redis-reuse')
      .send({ amount: 200 });

    expect(mutated.status).toBe(409);
    expect(mutated.body.error.code).toBe(IDEMPOTENCY_ERROR_CODES.REUSED);
    expect(calls()).toBe(1);
  });

  it('returns 409 IDEMPOTENCY_REQUEST_IN_PROGRESS during active lease and takes over after LEASE_MS', async () => {
    const { app, calls } = buildRedisApp((_req, res) => {
      res.status(201).json({ id: 'redis-recovered' });
    });

    const dummyReq = {
      method: 'POST',
      params: {},
      query: {},
      body: { amount: 300 },
    } as unknown as express.Request;
    const { fingerprintRequest } = await import('../src/fingerprint.js');
    const requestHash = fingerprintRequest(dummyReq, 'collections.create');

    await redisStore.create({
      organizationId: 'org-redis',
      userId: 'user-redis',
      method: 'POST',
      endpoint: 'collections.create',
      key: 'redis-stuck',
      requestHash,
      status: 'IN_PROGRESS',
      expiresAt: new Date(currentNow.getTime() + 3600_000),
      now: currentNow,
    });

    const inFlight = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'redis-stuck')
      .send({ amount: 300 });
    expect(inFlight.status).toBe(409);
    expect(inFlight.body.error.code).toBe(IDEMPOTENCY_ERROR_CODES.IN_PROGRESS);
    expect(calls()).toBe(0);

    currentNow = new Date(currentNow.getTime() + LEASE_MS + 5_000);
    const recovered = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'redis-stuck')
      .send({ amount: 300 });
    expect(recovered.status).toBe(201);
    expect(recovered.body.data).toEqual({ id: 'redis-recovered' });
    expect(calls()).toBe(1);
  });

  it('fails open when Redis throws ECONNREFUSED and reports 0 on pruneExpired', async () => {
    simulateConnRefused = true;
    const { app, calls } = buildRedisApp((_req, res) => {
      res.status(201).json({ id: 'redis-fail-open' });
    });

    const res = await request(app)
      .post('/collections')
      .set('Idempotency-Key', 'redis-down-key')
      .send({ amount: 75 });

    expect(res.status).toBe(201);
    expect(res.body.data).toEqual({ id: 'redis-fail-open' });
    expect(calls()).toBe(1);

    simulateConnRefused = false;
    expect(await redisStore.pruneExpired(currentNow)).toBe(0);
    expect(redisStore.isInfrastructureFailure({ code: 'NR_CLOSED' })).toBe(true);
    expect(
      redisStore.isInfrastructureFailure({ name: 'MaxRetriesPerRequestError' })
    ).toBe(true);
  });
});
