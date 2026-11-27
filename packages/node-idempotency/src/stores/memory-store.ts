import { randomUUID } from 'node:crypto';
import type {
  CreateIdempotencyInput,
  IdempotencyCompositeKey,
  IdempotencyRecord,
  IdempotencyStore,
  StoredIdempotencyRecord,
} from '../types.js';

export class UniqueConstraintViolationError extends Error {
  public readonly code = 'UNIQUE_VIOLATION';
  constructor() {
    super('Unique constraint failed on idempotency composite key');
    this.name = 'UniqueConstraintViolationError';
  }
}

/**
 * In-memory `IdempotencyStore` implementation for unit tests, local
 * development, and single-process servers.
 */
export class InMemoryIdempotencyStore implements IdempotencyStore {
  private readonly recordsById = new Map<string, IdempotencyRecord>();
  private readonly idByCompositeKey = new Map<string, string>();
  public simulateInfrastructureFailure = false;

  private compositeKeyString(key: IdempotencyCompositeKey): string {
    return JSON.stringify([
      key.organizationId,
      key.userId,
      key.method,
      key.endpoint,
      key.key,
    ]);
  }

  private checkInfra(): void {
    if (this.simulateInfrastructureFailure) {
      const err = new Error('Database connection unreachable');
      (err as Error & { code?: string }).code = 'P1001';
      throw err;
    }
  }

  async create(data: CreateIdempotencyInput): Promise<{ id: string }> {
    this.checkInfra();
    const now = data.now ?? new Date();
    const composite = this.compositeKeyString(data);
    const existingId = this.idByCompositeKey.get(composite);
    if (existingId !== undefined) {
      throw new UniqueConstraintViolationError();
    }

    const id = randomUUID();
    const record: IdempotencyRecord = {
      id,
      organizationId: data.organizationId,
      userId: data.userId,
      method: data.method,
      endpoint: data.endpoint,
      key: data.key,
      requestHash: data.requestHash,
      status: data.status,
      responseStatus: null,
      responseBody: null,
      createdAt: now,
      updatedAt: now,
      expiresAt: data.expiresAt,
    };

    this.recordsById.set(id, record);
    this.idByCompositeKey.set(composite, id);
    return { id };
  }

  async findUnique(
    where: IdempotencyCompositeKey
  ): Promise<StoredIdempotencyRecord | null> {
    this.checkInfra();
    const composite = this.compositeKeyString(where);
    const id = this.idByCompositeKey.get(composite);
    if (!id) return null;
    const record = this.recordsById.get(id);
    if (!record) return null;
    return {
      id: record.id,
      requestHash: record.requestHash,
      status: record.status,
      responseStatus: record.responseStatus,
      responseBody: record.responseBody,
      updatedAt: new Date(record.updatedAt.getTime()),
      expiresAt: new Date(record.expiresAt.getTime()),
    };
  }

  async takeOverLease(params: {
    id: string;
    expectedUpdatedAt: Date;
    expiresAt: Date;
    requestHash: string;
    now?: Date;
  }): Promise<boolean> {
    this.checkInfra();
    const record = this.recordsById.get(params.id);
    if (!record) return false;
    if (record.updatedAt.getTime() !== params.expectedUpdatedAt.getTime()) {
      return false;
    }
    record.updatedAt = params.now ?? new Date();
    record.expiresAt = params.expiresAt;
    record.requestHash = params.requestHash;
    record.status = 'IN_PROGRESS';
    return true;
  }

  async markCompleted(params: {
    id: string;
    responseStatus: number;
    responseBody: unknown;
  }): Promise<void> {
    this.checkInfra();
    const record = this.recordsById.get(params.id);
    if (!record) return;
    record.status = 'COMPLETED';
    record.responseStatus = params.responseStatus;
    record.responseBody =
      params.responseBody === undefined
        ? null
        : JSON.parse(JSON.stringify(params.responseBody));
    record.updatedAt = new Date();
  }

  async release(id: string): Promise<void> {
    this.checkInfra();
    const record = this.recordsById.get(id);
    if (!record) return;
    const composite = this.compositeKeyString(record);
    this.idByCompositeKey.delete(composite);
    this.recordsById.delete(id);
  }

  async pruneExpired(now: Date = new Date()): Promise<number> {
    this.checkInfra();
    let pruned = 0;
    for (const [id, record] of this.recordsById.entries()) {
      if (record.expiresAt.getTime() < now.getTime()) {
        const composite = this.compositeKeyString(record);
        this.idByCompositeKey.delete(composite);
        this.recordsById.delete(id);
        pruned++;
      }
    }
    return pruned;
  }

  isUniqueViolation(err: unknown): boolean {
    return (
      err instanceof UniqueConstraintViolationError ||
      (typeof err === 'object' &&
        err !== null &&
        (err as { code?: unknown }).code === 'P2002')
    );
  }

  isInfrastructureFailure(err: unknown): boolean {
    if (typeof err !== 'object' || err === null) return false;
    const code = (err as { code?: unknown }).code;
    if (
      typeof code === 'string' &&
      ['P2021', 'P2022', 'P1001', 'P1002', 'P1008', 'P1017'].includes(code)
    ) {
      return true;
    }
    const name = (err as { name?: unknown }).name;
    return (
      name === 'PrismaClientInitializationError' ||
      name === 'PrismaClientRustPanicError'
    );
  }

  /** Helper for inspecting store size in tests. */
  get size(): number {
    return this.recordsById.size;
  }

  /** Helper for clearing store in tests. */
  clear(): void {
    this.recordsById.clear();
    this.idByCompositeKey.clear();
  }
}
