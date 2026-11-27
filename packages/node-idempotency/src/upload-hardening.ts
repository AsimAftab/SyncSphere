import { AsyncResource } from 'node:async_hooks';
import multer, { MulterError, type Multer } from 'multer';
import type {
  ErrorRequestHandler,
  NextFunction,
  Request,
  RequestHandler,
  Response,
} from 'express';
import { UPLOAD_ERROR_CODES } from './constants.js';
import { SyncSphereHttpError } from './types.js';

export type SniffedFileType =
  | 'image/jpeg'
  | 'image/png'
  | 'application/pdf'
  | 'image/heic';

export type SniffTarget = 'image/jpeg' | 'image/png' | 'application/pdf';

const PNG_SIGNATURE = Buffer.from([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
]);
const PDF_SIGNATURE = Buffer.from('%PDF-', 'ascii');

const HEIF_BRANDS = new Set([
  'heic',
  'heix',
  'hevc',
  'hevx',
  'heim',
  'heis',
  'hevm',
  'hevs',
  'mif1',
  'msf1',
]);

const ALLOWED_IMAGE_MIME = new Set(['image/jpeg', 'image/jpg', 'image/png']);
const ALLOWED_DOCUMENT_MIME = new Set([
  'application/pdf',
  'image/jpeg',
  'image/jpg',
  'image/png',
]);

const IMAGE_SIGNATURES: ReadonlySet<SniffTarget> = new Set<SniffTarget>([
  'image/jpeg',
  'image/png',
]);
const DOCUMENT_SIGNATURES: ReadonlySet<SniffTarget> = new Set<SniffTarget>([
  'application/pdf',
  'image/jpeg',
  'image/png',
]);

/** Normalizes client-declared MIME types (`image/jpg` -> `image/jpeg`). */
export function normalizeMime(mimetype: string): string {
  const lower = mimetype.trim().toLowerCase();
  return lower === 'image/jpg' ? 'image/jpeg' : lower;
}

/**
 * Identifies a file buffer from its leading magic bytes rather than trusting
 * the client-supplied `Content-Type`.
 */
export function sniffFileType(buffer: Buffer): SniffedFileType | null {
  if (
    buffer.length >= 3 &&
    buffer[0] === 0xff &&
    buffer[1] === 0xd8 &&
    buffer[2] === 0xff
  ) {
    return 'image/jpeg';
  }
  if (buffer.length >= 8 && buffer.subarray(0, 8).equals(PNG_SIGNATURE)) {
    return 'image/png';
  }
  if (buffer.length >= 5 && buffer.subarray(0, 5).equals(PDF_SIGNATURE)) {
    return 'application/pdf';
  }
  // ISO-BMFF `ftyp` box at offset 4, brand at offset 8 (HEIC/HEIF).
  if (
    buffer.length >= 12 &&
    buffer.subarray(4, 8).toString('ascii') === 'ftyp'
  ) {
    const brand = buffer.subarray(8, 12).toString('ascii').toLowerCase();
    if (HEIF_BRANDS.has(brand)) return 'image/heic';
  }
  return null;
}

function formatBytes(bytes: number): string {
  if (bytes < 1024 * 1024) return `${Math.round(bytes / 1024)} KB`;
  const mb = bytes / (1024 * 1024);
  return Number.isInteger(mb) ? `${mb} MB` : `${mb.toFixed(1)} MB`;
}

/**
 * Translates a raw `MulterError` into a structured `SyncSphereHttpError` with
 * a stable machine-readable code (`413 UPLOAD_FILE_TOO_LARGE`,
 * `400 UPLOAD_UNEXPECTED_FIELD`, `400 UPLOAD_INVALID`) instead of falling
 * through to a generic 500.
 */
export function mapMulterError(
  err: MulterError,
  field: string,
  maxBytes: number
): SyncSphereHttpError {
  switch (err.code) {
    case 'LIMIT_FILE_SIZE':
      return new SyncSphereHttpError(
        `File is too large. Maximum size is ${formatBytes(maxBytes)}.`,
        {
          status: 413,
          code: UPLOAD_ERROR_CODES.TOO_LARGE,
          details: { field, maxBytes },
        }
      );
    case 'LIMIT_UNEXPECTED_FILE':
      return new SyncSphereHttpError(
        `Unexpected file field. Send the file as "${field}".`,
        {
          status: 400,
          code: UPLOAD_ERROR_CODES.UNEXPECTED_FIELD,
          details: { expectedField: field, receivedField: err.field ?? null },
        }
      );
    default:
      return new SyncSphereHttpError(`Malformed upload: ${err.message}`, {
        status: 400,
        code: UPLOAD_ERROR_CODES.INVALID,
        details: { multerCode: err.code, field },
      });
  }
}

/**
 * Validates `req.file.buffer` against the allowed magic-byte signatures and
 * the declared MIME type.
 */
export function verifySignature(
  req: Request,
  allowed: ReadonlySet<SniffTarget>
): SyncSphereHttpError | undefined {
  const file = req.file;
  if (!file?.buffer) return undefined;

  const sniffed = sniffFileType(file.buffer);

  if (sniffed === 'image/heic') {
    return new SyncSphereHttpError(
      'HEIC/HEIF images are not supported. Please upload a JPEG or PNG.',
      {
        status: 415,
        code: UPLOAD_ERROR_CODES.HEIC_UNSUPPORTED,
        details: { field: file.fieldname },
      }
    );
  }

  if (sniffed === null || !allowed.has(sniffed)) {
    return new SyncSphereHttpError(
      'File contents do not match a supported file type.',
      {
        status: 415,
        code: UPLOAD_ERROR_CODES.CONTENT_MISMATCH,
        details: { field: file.fieldname, declared: file.mimetype },
      }
    );
  }

  if (normalizeMime(file.mimetype) !== sniffed) {
    return new SyncSphereHttpError(
      `File contents (${sniffed}) do not match the declared type (${file.mimetype}).`,
      {
        status: 415,
        code: UPLOAD_ERROR_CODES.CONTENT_MISMATCH,
        details: {
          field: file.fieldname,
          declared: file.mimetype,
          actual: sniffed,
        },
      }
    );
  }

  return undefined;
}

function rejectUnsupported(label: string, mimetype: string): SyncSphereHttpError {
  return new SyncSphereHttpError(`Unsupported ${label}: ${mimetype}`, {
    status: 415,
    code: UPLOAD_ERROR_CODES.UNSUPPORTED_MEDIA_TYPE,
  });
}

function wrapUpload(
  handler: RequestHandler,
  opts: { field: string; maxBytes: number; sniff?: ReadonlySet<SniffTarget> }
): RequestHandler {
  return function uploadMiddleware(
    req: Request,
    res: Response,
    next: NextFunction
  ): void {
    // Preserve AsyncLocalStorage context across busboy stream events.
    handler(
      req,
      res,
      AsyncResource.bind((err?: unknown) => {
        if (err) {
          if (err instanceof MulterError) {
            return next(mapMulterError(err, opts.field, opts.maxBytes));
          }
          return next(err);
        }
        if (opts.sniff) {
          const invalid = verifySignature(req, opts.sniff);
          if (invalid) return next(invalid);
        }
        next();
      })
    );
  };
}

/**
 * Memory-backed Multer middleware for JPEG/PNG image uploads with magic-byte
 * verification and structured 413/400/415 error mapping.
 */
export function imageUpload(opts: {
  field: string;
  maxBytes?: number;
}): RequestHandler {
  const maxBytes = opts.maxBytes ?? 5 * 1024 * 1024;
  const upload: Multer = multer({
    storage: multer.memoryStorage(),
    limits: { fileSize: maxBytes },
    fileFilter: (_req, file, cb) => {
      if (ALLOWED_IMAGE_MIME.has(file.mimetype)) return cb(null, true);
      cb(rejectUnsupported('image type', file.mimetype));
    },
  });
  return wrapUpload(upload.single(opts.field), {
    field: opts.field,
    maxBytes,
    sniff: IMAGE_SIGNATURES,
  });
}

/**
 * Memory-backed Multer middleware for PDF/JPEG/PNG document uploads with
 * magic-byte verification and structured error mapping.
 */
export function documentUpload(opts: {
  field: string;
  maxBytes?: number;
}): RequestHandler {
  const maxBytes = opts.maxBytes ?? 10 * 1024 * 1024;
  const upload: Multer = multer({
    storage: multer.memoryStorage(),
    limits: { fileSize: maxBytes },
    fileFilter: (_req, file, cb) => {
      if (ALLOWED_DOCUMENT_MIME.has(file.mimetype)) return cb(null, true);
      cb(rejectUnsupported('document type', file.mimetype));
    },
  });
  return wrapUpload(upload.single(opts.field), {
    field: opts.field,
    maxBytes,
    sniff: DOCUMENT_SIGNATURES,
  });
}

/**
 * Standard response envelope middleware matching SalesSphere's
 * `{ success: true, data }` contract.
 */
export const responseEnvelope: RequestHandler = (_req, res, next) => {
  const originalJson = res.json.bind(res);
  res.json = (body: unknown) => {
    if (
      body !== null &&
      typeof body === 'object' &&
      'success' in (body as Record<string, unknown>) &&
      typeof (body as Record<string, unknown>).success === 'boolean'
    ) {
      return originalJson(body);
    }
    if (res.statusCode >= 400) {
      return originalJson(body);
    }
    return originalJson({ success: true, data: body });
  };
  next();
};

/**
 * Express error handler that serializes `SyncSphereHttpError` and raw
 * `MulterError` instances into `{ success: false, error: { message, code, status, details } }`.
 */
export const syncSphereErrorHandler: ErrorRequestHandler = (
  err: unknown,
  _req: Request,
  res: Response,
  _next: NextFunction
) => {
  if (err instanceof SyncSphereHttpError) {
    res.status(err.status).json({
      success: false,
      error: {
        message: err.message,
        code: err.code,
        status: err.status,
        ...(err.details !== undefined ? { details: err.details } : {}),
      },
    });
    return;
  }

  if (err instanceof MulterError) {
    const status = err.code === 'LIMIT_FILE_SIZE' ? 413 : 400;
    const code =
      err.code === 'LIMIT_FILE_SIZE'
        ? UPLOAD_ERROR_CODES.TOO_LARGE
        : err.code === 'LIMIT_UNEXPECTED_FILE'
          ? UPLOAD_ERROR_CODES.UNEXPECTED_FIELD
          : UPLOAD_ERROR_CODES.INVALID;
    res.status(status).json({
      success: false,
      error: {
        message: err.message,
        code,
        status,
        details: { multerCode: err.code, field: err.field ?? null },
      },
    });
    return;
  }

  const message = err instanceof Error ? err.message : 'Internal server error';
  res.status(500).json({
    success: false,
    error: {
      message,
      code: 'INTERNAL_ERROR',
      status: 500,
    },
  });
};
