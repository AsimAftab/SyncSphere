import type { Request, RequestHandler, Response } from 'express';
import {
  DEFAULT_TTL_MS,
  IDEMPOTENCY_ERROR_CODES,
  IDEMPOTENCY_HEADER,
  IDEMPOTENT_REPLAY_HEADER,
  LEASE_MS,
  MAX_KEY_LENGTH,
  MAX_STORED_BODY_BYTES,
} from './constants.js';
import { fingerprintRequest } from './fingerprint.js';
import {
  SyncSphereHttpError,
  type IdempotencyCompositeKey,
  type IdempotencyLogger,
  type IdempotencyRouteOptions,
  type IdempotencyRuntimeConfig,
  type IdempotencyScope,
} from './types.js';

const REPLAYED = Symbol('syncsphere.idempotency.replayed');

const noopLogger: IdempotencyLogger = {
  debug: () => {},
  info: () => {},
  warn: () => {},
  error: () => {},
};

/**
 * Default scope resolver: looks for `req.auth` or `req.user` carrying
 * `{ organizationId, userId }`, or headers `x-organization-id` / `x-user-id`
 * when configured for internal/gateway services.
 */
export function defaultScopeResolver(req: Request): IdempotencyScope | null {
  const anyReq = req as Request & {
    auth?: { organizationId?: string; userId?: string };
    user?: { organizationId?: string; userId?: string };
  };
  const organizationId =
    anyReq.auth?.organizationId ??
    anyReq.user?.organizationId ??
    req.get('x-organization-id');
  const userId =
    anyReq.auth?.userId ?? anyReq.user?.userId ?? req.get('x-user-id');

  if (!organizationId || !userId) return null;
  return { organizationId, userId };
}

function replayResponse(
  res: Response,
  replayHeaderName: string,
  status: number,
  body: unknown
): void {
  res.setHeader(replayHeaderName, 'true');
  res.status(status);
  // A stored `null` body means the original response carried no JSON body
  // (e.g. a 204 No Content); calling `res.json(null)` would emit `"null"`.
  if (body === null || body === undefined) {
    res.end();
    return;
  }
  res.json(body);
}

/**
 * Creates a reusable `idempotency({ endpoint })` middleware factory bound to
 * the given store, scope resolver, and runtime configuration.
 *
 * Placement matters: mount this as the LAST middleware before the controller:
 *   1. After auth/tenant middleware so the key is scoped per `(organizationId, userId)`.
 *   2. After `multer` (`imageUpload` / `documentUpload`) so `req.body` and
 *      `req.file` exist for SHA-256 fingerprinting and short-circuiting happens
 *      BEFORE external side effects (e.g. Cloudinary/S3 uploads).
 *   3. After any app-level `responseEnvelope` middleware so the `res.json`
 *      wrapper installed here is the outer one and captures the controller's
 *      raw payload.
 */
export function createIdempotencyMiddleware(
  config: IdempotencyRuntimeConfig
): (opts: IdempotencyRouteOptions) => RequestHandler {
  const store = config.store;
  const resolveScope = config.resolveScope ?? defaultScopeResolver;
  const logger = config.logger ?? noopLogger;
  const defaultTtlMs = config.defaultTtlMs ?? DEFAULT_TTL_MS;
  const defaultLeaseMs = config.leaseMs ?? LEASE_MS;
  const maxKeyLength = config.maxKeyLength ?? MAX_KEY_LENGTH;
  const maxStoredBodyBytes = config.maxStoredBodyBytes ?? MAX_STORED_BODY_BYTES;
  const headerName = config.headerName ?? IDEMPOTENCY_HEADER;
  const replayHeaderName = config.replayHeaderName ?? IDEMPOTENT_REPLAY_HEADER;
  const clock = config.clock ?? (() => new Date());

  return function idempotency(opts: IdempotencyRouteOptions): RequestHandler {
    const ttlMs = opts.ttlMs ?? defaultTtlMs;
    const leaseMs = opts.leaseMs ?? defaultLeaseMs;
    const endpoint = opts.endpoint;

    return function idempotencyMiddleware(req, res, next): void {
      const rawKey = req.get(headerName);
      if (rawKey === undefined) return next();

      const key = rawKey.trim();
      if (key.length === 0 || key.length > maxKeyLength) {
        return next(
          new SyncSphereHttpError(
            `${headerName} must be between 1 and ${maxKeyLength} characters`,
            { status: 400, code: IDEMPOTENCY_ERROR_CODES.INVALID }
          )
        );
      }

      const scope = resolveScope(req);
      // Nothing to scope the key by (e.g. unauthenticated or unscoped route):
      // fall through rather than keying on a shared global bucket.
      if (!scope?.organizationId || !scope?.userId) return next();

      const compositeKey: IdempotencyCompositeKey = {
        organizationId: scope.organizationId,
        userId: scope.userId,
        method: req.method,
        endpoint,
        key,
      };
      const requestHash = fingerprintRequest(req, endpoint);

      void (async () => {
        let recordId: string;
        try {
          recordId = await reserve();
        } catch (err) {
          if (err === REPLAYED) return;
          if (store.isInfrastructureFailure(err)) {
            logger.error(
              { err, endpoint, key },
              'Idempotency store unavailable — proceeding without replay protection'
            );
            next();
            return;
          }
          next(err);
          return;
        }

        captureAndPersist(recordId);
        next();
      })();

      async function reserve(): Promise<string> {
        const now = clock();
        const expiresAt = new Date(now.getTime() + ttlMs);

        try {
          const created = await store.create({
            ...compositeKey,
            requestHash,
            status: 'IN_PROGRESS',
            expiresAt,
            now,
          });
          return created.id;
        } catch (err) {
          if (!store.isUniqueViolation(err)) throw err;
        }

        const existing = await store.findUnique(compositeKey);

        // Pruned in the narrow gap between failed create and findUnique, or
        // expired while waiting for the background pruner. Release and retry
        // create once; a second conflict is a genuine race.
        if (!existing || existing.expiresAt.getTime() <= now.getTime()) {
          if (existing) {
            await store.release(existing.id);
          }
          const created = await store.create({
            ...compositeKey,
            requestHash,
            status: 'IN_PROGRESS',
            expiresAt,
            now,
          });
          return created.id;
        }

        if (existing.requestHash !== requestHash) {
          throw new SyncSphereHttpError(
            `This ${headerName} was already used for a different request`,
            { status: 409, code: IDEMPOTENCY_ERROR_CODES.REUSED }
          );
        }

        if (existing.status === 'COMPLETED') {
          logger.debug({ endpoint, key }, 'Idempotent replay');
          replayResponse(
            res,
            replayHeaderName,
            existing.responseStatus ?? 200,
            existing.responseBody ?? null
          );
          throw REPLAYED;
        }

        // Still IN_PROGRESS. Inside the lease window the first attempt may
        // still complete, so returning 409 prevents duplicate side effects.
        const leaseExpired =
          now.getTime() - existing.updatedAt.getTime() > leaseMs;
        if (!leaseExpired) {
          throw new SyncSphereHttpError(
            'An identical request is already being processed',
            { status: 409, code: IDEMPOTENCY_ERROR_CODES.IN_PROGRESS }
          );
        }

        // Compare-and-set on `updatedAt` so two simultaneous takeovers cannot
        // both win.
        const wonTakeover = await store.takeOverLease({
          id: existing.id,
          expectedUpdatedAt: existing.updatedAt,
          expiresAt,
          requestHash,
          now,
        });
        if (!wonTakeover) {
          throw new SyncSphereHttpError(
            'An identical request is already being processed',
            { status: 409, code: IDEMPOTENCY_ERROR_CODES.IN_PROGRESS }
          );
        }
        logger.warn({ endpoint, key }, 'Idempotency lease expired — taking over');
        return existing.id;
      }

      function captureAndPersist(recordId: string): void {
        let captured: { status: number; body: unknown } | undefined;

        const chainedJson = res.json.bind(res);
        res.json = (body: unknown) => {
          if (res.statusCode < 400) {
            captured = { status: res.statusCode, body };
          }
          return chainedJson(body);
        };

        let settled = false;
        const settle = (completed: boolean) => {
          if (settled) return;
          settled = true;
          void persist(completed);
        };

        res.on('finish', () => settle(true));
        // `close` also fires when the client hangs up mid-response;
        // `writableEnded` distinguishes a completed response from an aborted socket.
        res.on('close', () => settle(res.writableEnded));

        async function persist(completed: boolean): Promise<void> {
          try {
            // Release reservation on any non-2xx/3xx or aborted connection so
            // transient errors (e.g. 502 UPLOAD_FAILED) stay retryable.
            if (!completed || res.statusCode >= 400) {
              await store.release(recordId);
              return;
            }

            const body = captured?.body ?? null;
            const serialized = body === null ? 'null' : JSON.stringify(body);
            if (
              serialized !== undefined &&
              Buffer.byteLength(serialized) > maxStoredBodyBytes
            ) {
              logger.warn(
                { endpoint, key },
                'Idempotent response too large to store — releasing key'
              );
              await store.release(recordId);
              return;
            }

            await store.markCompleted({
              id: recordId,
              responseStatus: captured?.status ?? res.statusCode,
              responseBody: body,
            });
          } catch (err) {
            // Never surface a bookkeeping failure into a response that has
            // already been sent — the client's write succeeded either way.
            logger.error(
              { err, endpoint, key },
              'Failed to persist idempotency record'
            );
          }
        }
      }
    };
  };
}
