import type { IdempotencyLogger, IdempotencyStore } from './types.js';

/**
 * Deletes expired idempotency replay records across all organizations/users.
 */
export async function pruneExpiredIdempotencyRecords(
  store: IdempotencyStore,
  now: Date = new Date()
): Promise<number> {
  return store.pruneExpired(now);
}

export interface PrunerHandle {
  stop(): void;
}

/**
 * Starts a periodic background sweep that deletes expired idempotency records.
 * Uses `.unref()` on the timer so it never prevents clean Node shutdown.
 */
export function startIdempotencyPruner(opts: {
  store: IdempotencyStore;
  intervalMs?: number;
  logger?: IdempotencyLogger;
}): PrunerHandle {
  const intervalMs = opts.intervalMs ?? 60 * 60 * 1000; // Default: 1 hour
  const timer = setInterval(() => {
    void (async () => {
      try {
        const count = await pruneExpiredIdempotencyRecords(opts.store);
        if (count > 0) {
          opts.logger?.info({ count }, 'Pruned expired idempotency records');
        }
      } catch (err) {
        opts.logger?.warn({ err }, 'Idempotency prune sweep failed');
      }
    })();
  }, intervalMs);

  timer.unref?.();

  return {
    stop() {
      clearInterval(timer);
    },
  };
}
