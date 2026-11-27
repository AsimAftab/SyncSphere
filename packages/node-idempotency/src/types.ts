import type { Request } from 'express';

export type IdempotencyStatus = 'IN_PROGRESS' | 'COMPLETED';

export interface IdempotencyScope {
  organizationId: string;
  userId: string;
}

export interface IdempotencyCompositeKey {
  organizationId: string;
  userId: string;
  method: string;
  endpoint: string;
  key: string;
}

export interface IdempotencyRecord {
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
  createdAt: Date;
  updatedAt: Date;
  expiresAt: Date;
}

export type StoredIdempotencyRecord = Pick<
  IdempotencyRecord,
  'id' | 'requestHash' | 'status' | 'responseStatus' | 'responseBody' | 'updatedAt' | 'expiresAt'
>;

export interface CreateIdempotencyInput extends IdempotencyCompositeKey {
  requestHash: string;
  status: IdempotencyStatus;
  expiresAt: Date;
  now?: Date;
}

/**
 * Storage adapter interface for `Idempotency-Key` state management.
 */
export interface IdempotencyStore {
  /**
   * Reserves a new `IN_PROGRESS` record. Must throw an error recognized by
   * `isUniqueViolation` if `(organizationId, userId, method, endpoint, key)`
   * already exists.
   */
  create(data: CreateIdempotencyInput): Promise<{ id: string }>;

  /** Looks up an existing record by its 5-part composite key. */
  findUnique(where: IdempotencyCompositeKey): Promise<StoredIdempotencyRecord | null>;

  /**
   * Optimistically takes over an expired `IN_PROGRESS` lease using
   * compare-and-set on `expectedUpdatedAt`. Returns `true` if this caller won
   * the lease takeover, or `false` if another caller beat it.
   */
  takeOverLease(params: {
    id: string;
    expectedUpdatedAt: Date;
    expiresAt: Date;
    requestHash: string;
    now?: Date;
  }): Promise<boolean>;

  /** Marks a reservation `COMPLETED` with the captured status and JSON payload. */
  markCompleted(params: {
    id: string;
    responseStatus: number;
    responseBody: unknown;
  }): Promise<void>;

  /** Deletes a reservation (used on >= 400 error, client hangup, or oversized body). */
  release(id: string): Promise<void>;

  /** Deletes all records where `expiresAt < now`. Returns deleted count. */
  pruneExpired(now?: Date): Promise<number>;

  /** Identifies whether an error thrown by `create` is a unique constraint collision. */
  isUniqueViolation(err: unknown): boolean;

  /**
   * Identifies whether an error indicates the backing store itself is
   * unreachable or unmigrated, allowing the middleware to fail open.
   */
  isInfrastructureFailure(err: unknown): boolean;
}

export interface IdempotencyLogger {
  debug(meta: Record<string, unknown>, msg: string): void;
  info(meta: Record<string, unknown>, msg: string): void;
  warn(meta: Record<string, unknown>, msg: string): void;
  error(meta: Record<string, unknown>, msg: string): void;
}

export type ScopeResolver = (req: Request) => IdempotencyScope | null | undefined;

export interface IdempotencyRuntimeConfig {
  store: IdempotencyStore;
  resolveScope?: ScopeResolver;
  logger?: IdempotencyLogger;
  defaultTtlMs?: number;
  leaseMs?: number;
  maxKeyLength?: number;
  maxStoredBodyBytes?: number;
  headerName?: string;
  replayHeaderName?: string;
  clock?: () => Date;
}

export interface IdempotencyRouteOptions {
  /**
   * Logical route name, e.g. `collections.create`.
   * Deliberately not `req.originalUrl` so path IDs or query strings cannot
   * fragment the key across retries.
   */
  endpoint: string;
  ttlMs?: number;
  leaseMs?: number;
}

/**
 * Structured HTTP error emitted by SyncSphere middleware (`idempotency` and
 * `upload-hardening`). Compatible with standard Express error handlers and
 * SalesSphere's `{ success: false, error: { message, code, status, details } }`
 * envelope.
 */
export class SyncSphereHttpError extends Error {
  public readonly status: number;
  public readonly code: string;
  public readonly details?: unknown;
  public readonly expose: boolean = true;

  constructor(
    message: string,
    opts: { status: number; code: string; details?: unknown }
  ) {
    super(message);
    this.name = 'SyncSphereHttpError';
    this.status = opts.status;
    this.code = opts.code;
    this.details = opts.details;
    Object.setPrototypeOf(this, new.target.prototype);
  }
}
