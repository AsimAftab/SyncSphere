/**
 * Shared constants for the SyncSphere idempotency & upload hardening middleware.
 */

export const IDEMPOTENCY_HEADER = 'Idempotency-Key';
export const IDEMPOTENT_REPLAY_HEADER = 'Idempotent-Replay';

/** Maximum character length accepted for an `Idempotency-Key` header. */
export const MAX_KEY_LENGTH = 200;

/**
 * Default replay TTL: 7 days.
 * An offline mobile outbox can hold a queued mutation across weekends or field
 * trips, so the replay key must outlive every retry the client may still make.
 */
export const DEFAULT_TTL_MS = 7 * 24 * 60 * 60 * 1000;

/**
 * Default in-progress lease duration: 60 seconds.
 * If a worker crashes mid-write, another retry after this window may take over
 * the reservation via compare-and-set on `updatedAt`.
 */
export const LEASE_MS = 60_000;

/**
 * Responses larger than 64 KB are not persisted — storing huge payloads in the
 * idempotency table costs more than re-running the handler.
 */
export const MAX_STORED_BODY_BYTES = 64 * 1024;

export const IDEMPOTENCY_ERROR_CODES = {
  /** Header present but empty or longer than MAX_KEY_LENGTH (400). */
  INVALID: 'IDEMPOTENCY_KEY_INVALID',
  /** Same key reused with a different request payload or file hash (409). */
  REUSED: 'IDEMPOTENCY_KEY_REUSED',
  /** First attempt is still executing within its active lease window (409). */
  IN_PROGRESS: 'IDEMPOTENCY_REQUEST_IN_PROGRESS',
} as const;

export const UPLOAD_ERROR_CODES = {
  /** File exceeded the route's byte cap (413). */
  TOO_LARGE: 'UPLOAD_FILE_TOO_LARGE',
  /** Multipart part used an unexpected field name (400). */
  UNEXPECTED_FIELD: 'UPLOAD_UNEXPECTED_FIELD',
  /** Any other malformed multipart request (400). */
  INVALID: 'UPLOAD_INVALID',
  /** Declared Content-Type is allowed, but magic bytes disagree (415). */
  CONTENT_MISMATCH: 'UPLOAD_CONTENT_MISMATCH',
  /** HEIC/HEIF detected; rejected with dedicated code for client copy (415). */
  HEIC_UNSUPPORTED: 'UPLOAD_HEIC_UNSUPPORTED',
  /** Unsupported declared MIME type (415). */
  UNSUPPORTED_MEDIA_TYPE: 'UNSUPPORTED_MEDIA_TYPE',
} as const;
