import { createHash } from 'node:crypto';
import type { Request } from 'express';

/**
 * Deterministic JSON serialization: object key order never alters the digest,
 * and `undefined` properties are omitted just like `JSON.stringify`.
 */
export function stableStringify(value: unknown): string {
  if (value === null || typeof value !== 'object') {
    return JSON.stringify(value) ?? 'null';
  }
  if (Array.isArray(value)) {
    return `[${value.map(stableStringify).join(',')}]`;
  }
  const entries = Object.entries(value as Record<string, unknown>)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    .map(([k, v]) => `${JSON.stringify(k)}:${stableStringify(v)}`);
  return `{${entries.join(',')}}`;
}

interface FileFingerprint {
  field: string;
  name: string;
  size: number;
  sha256: string;
}

function fingerprintMulterFile(file: Express.Multer.File): FileFingerprint {
  return {
    field: file.fieldname,
    name: file.originalname,
    size: file.size,
    // Hash the actual buffer bytes so two different photos sent under the same
    // filename and Idempotency-Key are caught as a 409 key reuse.
    sha256: createHash('sha256')
      .update(file.buffer ?? Buffer.alloc(0))
      .digest('hex'),
  };
}

/**
 * Computes a deterministic SHA-256 fingerprint over the request's method,
 * logical endpoint identifier, route params, query parameters, parsed body,
 * and any uploaded file buffers (`req.file` or `req.files`).
 */
export function fingerprintRequest(req: Request, endpoint: string): string {
  const singleFile = req.file ? fingerprintMulterFile(req.file) : null;

  let multiFiles: FileFingerprint[] | null = null;
  if (req.files) {
    if (Array.isArray(req.files)) {
      multiFiles = req.files.map(fingerprintMulterFile);
    } else {
      const flattened: Express.Multer.File[] = [];
      for (const key of Object.keys(req.files).sort()) {
        const list = req.files[key];
        if (Array.isArray(list)) flattened.push(...list);
      }
      multiFiles = flattened.map(fingerprintMulterFile);
    }
  }

  return createHash('sha256')
    .update(
      stableStringify({
        method: req.method,
        endpoint,
        params: req.params ?? {},
        query: req.query ?? {},
        body: req.body ?? null,
        file: singleFile,
        ...(multiFiles !== null ? { files: multiFiles } : {}),
      })
    )
    .digest('hex');
}
