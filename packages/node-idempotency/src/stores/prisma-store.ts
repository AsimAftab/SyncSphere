import type {
  CreateIdempotencyInput,
  IdempotencyCompositeKey,
  IdempotencyStore,
  StoredIdempotencyRecord,
} from '../types.js';

/**
 * Minimal duck-typed contract for Prisma's generated `prisma.idempotencyRecord`
 * delegate, avoiding a hard runtime dependency on a specific `@prisma/client`
 * build path.
 */
export interface PrismaIdempotencyDelegate {
  create(args: {
    data: CreateIdempotencyInput;
    select: { id: true };
  }): Promise<{ id: string }>;
  findUnique(args: {
    where: {
      organizationId_userId_method_endpoint_key: IdempotencyCompositeKey;
    };
    select: {
      id: true;
      requestHash: true;
      status: true;
      responseStatus: true;
      responseBody: true;
      updatedAt: true;
      expiresAt: true;
    };
  }): Promise<StoredIdempotencyRecord | null>;
  updateMany(args: {
    where: { id: string; updatedAt: Date };
    data: { expiresAt: Date; requestHash: string };
  }): Promise<{ count: number }>;
  update(args: {
    where: { id: string };
    data: {
      status: 'COMPLETED';
      responseStatus: number;
      responseBody: unknown;
    };
  }): Promise<unknown>;
  deleteMany(args: {
    where: { id?: string; expiresAt?: { lt: Date } };
  }): Promise<{ count: number }>;
}

export interface PrismaStoreOptions {
  /**
   * Value passed for SQL NULL in JSON columns (e.g. `Prisma.DbNull`).
   * Defaults to `null`.
   */
  dbNull?: unknown;
}

/**
 * Production `IdempotencyStore` backed by Prisma (`prisma.idempotencyRecord`).
 * Matches the exact SalesSphere ERP schema and error semantics.
 */
export class PrismaIdempotencyStore implements IdempotencyStore {
  private readonly delegate: PrismaIdempotencyDelegate;
  private readonly dbNull: unknown;

  constructor(delegate: PrismaIdempotencyDelegate, opts?: PrismaStoreOptions) {
    this.delegate = delegate;
    this.dbNull = opts?.dbNull ?? null;
  }

  async create(data: CreateIdempotencyInput): Promise<{ id: string }> {
    const { now: _now, ...prismaData } = data;
    return this.delegate.create({
      data: prismaData,
      select: { id: true },
    });
  }

  async findUnique(
    where: IdempotencyCompositeKey
  ): Promise<StoredIdempotencyRecord | null> {
    return this.delegate.findUnique({
      where: {
        organizationId_userId_method_endpoint_key: where,
      },
      select: {
        id: true,
        requestHash: true,
        status: true,
        responseStatus: true,
        responseBody: true,
        updatedAt: true,
        expiresAt: true,
      },
    });
  }

  async takeOverLease(params: {
    id: string;
    expectedUpdatedAt: Date;
    expiresAt: Date;
    requestHash: string;
  }): Promise<boolean> {
    const taken = await this.delegate.updateMany({
      where: { id: params.id, updatedAt: params.expectedUpdatedAt },
      data: {
        expiresAt: params.expiresAt,
        requestHash: params.requestHash,
      },
    });
    return taken.count > 0;
  }

  async markCompleted(params: {
    id: string;
    responseStatus: number;
    responseBody: unknown;
  }): Promise<void> {
    await this.delegate.update({
      where: { id: params.id },
      data: {
        status: 'COMPLETED',
        responseStatus: params.responseStatus,
        responseBody: params.responseBody ?? this.dbNull,
      },
    });
  }

  async release(id: string): Promise<void> {
    await this.delegate.deleteMany({ where: { id } });
  }

  async pruneExpired(now: Date = new Date()): Promise<number> {
    const { count } = await this.delegate.deleteMany({
      where: { expiresAt: { lt: now } },
    });
    return count;
  }

  isUniqueViolation(err: unknown): boolean {
    return (
      typeof err === 'object' &&
      err !== null &&
      (err as { code?: unknown }).code === 'P2002'
    );
  }

  isInfrastructureFailure(err: unknown): boolean {
    if (typeof err !== 'object' || err === null) return false;
    const name = (err as { name?: unknown }).name;
    if (
      name === 'PrismaClientInitializationError' ||
      name === 'PrismaClientRustPanicError'
    ) {
      return true;
    }
    const code = (err as { code?: unknown }).code;
    if (typeof code === 'string') {
      // P2021 table missing, P2022 column missing, P1001/P1002/P1008/P1017 unreachable/timeout
      return ['P2021', 'P2022', 'P1001', 'P1002', 'P1008', 'P1017'].includes(
        code
      );
    }
    return false;
  }
}
