import type {
  CreateIdempotencyInput,
  IdempotencyCompositeKey,
  IdempotencyStatus,
  IdempotencyStore,
  StoredIdempotencyRecord,
} from '../types.js';
import { UniqueConstraintViolationError } from './memory-store.js';

export const DEFAULT_REDIS_KEY_PREFIX = 'syncsphere:idemp:';

/**
 * Minimal duck-typed Redis client contract compatible with `ioredis`,
 * `node-redis` wrappers, and in-memory test doubles without requiring a
 * runtime Redis dependency.
 */
export interface RedisClientLike {
  get(key: string): Promise<string | null>;
  set(key: string, value: string, ...args: unknown[]): Promise<unknown>;
  del(key: string | string[]): Promise<number>;
}

export interface RedisStoreOptions {
  /**
   * Prefix prepended to each composite key in Redis.
   * Defaults to `'syncsphere:idemp:'`.
   */
  keyPrefix?: string;
}

interface SerializedRedisRecord {
  id: string;
  organizationId: string;
  userId: string;
  method: string;
  endpoint: string;
  key: string;
  requestHash: string;
  status: IdempotencyStatus;
  responseStatus: number | null;
  responseBody: unknown;
  createdAt: string;
  updatedAt: string;
  expiresAt: string;
}

const REDIS_INFRA_ERROR_CODES = new Set([
  'ECONNREFUSED',
  'ECONNRESET',
  'ETIMEDOUT',
  'EHOSTUNREACH',
  'ENETUNREACH',
  'ENOTFOUND',
  'EPIPE',
  'NR_CLOSED',
  'ERR_REDIS_CONNECTION_CLOSED',
]);

const REDIS_INFRA_ERROR_NAMES = new Set([
  'MaxRetriesPerRequestError',
  'ClientClosedError',
  'ConnectionTimeoutError',
  'SocketClosedUnexpectedlyError',
  'DisconnectsClientError',
  'ClusterAllFailedError',
]);

/**
 * Distributed `IdempotencyStore` backed by Redis (`ioredis` or `node-redis`).
 * Uses native `PX` millisecond TTL expiration so background pruning is a no-op.
 */
export class RedisIdempotencyStore implements IdempotencyStore {
  private readonly client: RedisClientLike;
  private readonly keyPrefix: string;

  constructor(client: RedisClientLike, opts?: RedisStoreOptions) {
    this.client = client;
    this.keyPrefix = opts?.keyPrefix ?? DEFAULT_REDIS_KEY_PREFIX;
  }

  private toRedisKey(key: IdempotencyCompositeKey): string {
    return `${this.keyPrefix}${JSON.stringify([
      key.organizationId,
      key.userId,
      key.method,
      key.endpoint,
      key.key,
    ])}`;
  }

  async create(data: CreateIdempotencyInput): Promise<{ id: string }> {
    const now = data.now ?? new Date();
    const redisKey = this.toRedisKey(data);

    const existing = await this.client.get(redisKey);
    if (existing !== null) {
      throw new UniqueConstraintViolationError();
    }

    const ttlMs = Math.max(1, data.expiresAt.getTime() - now.getTime());
    const record: SerializedRedisRecord = {
      id: redisKey,
      organizationId: data.organizationId,
      userId: data.userId,
      method: data.method,
      endpoint: data.endpoint,
      key: data.key,
      requestHash: data.requestHash,
      status: data.status,
      responseStatus: null,
      responseBody: null,
      createdAt: now.toISOString(),
      updatedAt: now.toISOString(),
      expiresAt: data.expiresAt.toISOString(),
    };

    const res = await this.client.set(
      redisKey,
      JSON.stringify(record),
      'NX',
      'PX',
      ttlMs
    );
    if (res === null) {
      throw new UniqueConstraintViolationError();
    }

    return { id: redisKey };
  }

  async findUnique(
    where: IdempotencyCompositeKey
  ): Promise<StoredIdempotencyRecord | null> {
    const redisKey = this.toRedisKey(where);
    const raw = await this.client.get(redisKey);
    if (!raw) return null;

    const parsed = JSON.parse(raw) as SerializedRedisRecord;
    return {
      id: parsed.id ?? redisKey,
      requestHash: parsed.requestHash,
      status: parsed.status,
      responseStatus: parsed.responseStatus,
      responseBody: parsed.responseBody,
      updatedAt: new Date(parsed.updatedAt),
      expiresAt: new Date(parsed.expiresAt),
    };
  }

  async takeOverLease(params: {
    id: string;
    expectedUpdatedAt: Date;
    expiresAt: Date;
    requestHash: string;
    now?: Date;
  }): Promise<boolean> {
    const raw = await this.client.get(params.id);
    if (!raw) return false;

    const record = JSON.parse(raw) as SerializedRedisRecord;
    if (
      new Date(record.updatedAt).getTime() !==
      params.expectedUpdatedAt.getTime()
    ) {
      return false;
    }

    const now = params.now ?? new Date();
    const ttlMs = Math.max(1, params.expiresAt.getTime() - now.getTime());
    const updated: SerializedRedisRecord = {
      ...record,
      status: 'IN_PROGRESS',
      requestHash: params.requestHash,
      updatedAt: now.toISOString(),
      expiresAt: params.expiresAt.toISOString(),
    };

    await this.client.set(params.id, JSON.stringify(updated), 'PX', ttlMs);
    return true;
  }

  async markCompleted(params: {
    id: string;
    responseStatus: number;
    responseBody: unknown;
  }): Promise<void> {
    const raw = await this.client.get(params.id);
    if (!raw) return;

    const record = JSON.parse(raw) as SerializedRedisRecord;
    const now = new Date();
    const ttlMs = Math.max(
      1,
      new Date(record.expiresAt).getTime() - now.getTime()
    );
    const updated: SerializedRedisRecord = {
      ...record,
      status: 'COMPLETED',
      responseStatus: params.responseStatus,
      responseBody:
        params.responseBody === undefined
          ? null
          : JSON.parse(JSON.stringify(params.responseBody)),
      updatedAt: now.toISOString(),
    };

    await this.client.set(params.id, JSON.stringify(updated), 'PX', ttlMs);
  }

  async release(id: string): Promise<void> {
    await this.client.del(id);
  }

  async pruneExpired(_now?: Date): Promise<number> {
    // Redis natively expires keys via PX millisecond TTLs.
    return 0;
  }

  isUniqueViolation(err: unknown): boolean {
    return (
      err instanceof UniqueConstraintViolationError ||
      (typeof err === 'object' &&
        err !== null &&
        (err as { code?: unknown }).code === 'UNIQUE_VIOLATION')
    );
  }

  isInfrastructureFailure(err: unknown): boolean {
    if (typeof err !== 'object' || err === null) return false;

    const code = (err as { code?: unknown }).code;
    if (typeof code === 'string' && REDIS_INFRA_ERROR_CODES.has(code)) {
      return true;
    }

    const name = (err as { name?: unknown }).name;
    if (typeof name === 'string' && REDIS_INFRA_ERROR_NAMES.has(name)) {
      return true;
    }

    const message = (err as { message?: unknown }).message;
    if (
      typeof message === 'string' &&
      /ECONNREFUSED|NR_CLOSED|MaxRetriesPerRequestError|Connection is closed|The client is closed/i.test(
        message
      )
    ) {
      return true;
    }

    return false;
  }
}
