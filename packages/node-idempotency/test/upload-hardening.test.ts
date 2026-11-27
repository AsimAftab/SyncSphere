import { describe, expect, it } from 'vitest';
import express from 'express';
import request from 'supertest';
import {
  createIdempotencyMiddleware,
  IDEMPOTENT_REPLAY_HEADER,
  imageUpload,
  InMemoryIdempotencyStore,
  responseEnvelope,
  sniffFileType,
  syncSphereErrorHandler,
  UPLOAD_ERROR_CODES,
} from '../src/index.js';

const VALID_JPEG = Buffer.from([
  0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01,
]);

const VALID_PNG = Buffer.from([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
]);

const HEIC_BUFFER = Buffer.concat([
  Buffer.from([0x00, 0x00, 0x00, 0x18]),
  Buffer.from('ftypheic', 'ascii'),
  Buffer.from([0x00, 0x00, 0x00, 0x00]),
]);

describe('upload hardening & multipart idempotency', () => {
  it('sniffs JPEG, PNG, PDF, and HEIC magic bytes accurately', () => {
    expect(sniffFileType(VALID_JPEG)).toBe('image/jpeg');
    expect(sniffFileType(VALID_PNG)).toBe('image/png');
    expect(sniffFileType(Buffer.from('%PDF-1.7\n', 'ascii'))).toBe(
      'application/pdf'
    );
    expect(sniffFileType(HEIC_BUFFER)).toBe('image/heic');
    expect(sniffFileType(Buffer.from('plain text', 'ascii'))).toBeNull();
  });

  it('maps Multer file size and unexpected field errors to 413 and 400, and rejects spoofed magic bytes with 415', async () => {
    const store = new InMemoryIdempotencyStore();
    const idempotency = createIdempotencyMiddleware({
      store,
      resolveScope: () => ({ organizationId: 'org-1', userId: 'user-1' }),
    });

    let uploadsProcessed = 0;
    const app = express();
    app.use(responseEnvelope);
    app.post(
      '/parties/:id/images',
      imageUpload({ field: 'image', maxBytes: 1024 }),
      idempotency({ endpoint: 'parties.uploadImage' }),
      (req, res) => {
        uploadsProcessed += 1;
        res.status(201).json({
          entityId: req.params.id,
          slot: Number(req.body.imageNumber ?? 1),
          url: `https://cdn.example.com/${req.params.id}/${req.body.imageNumber ?? 1}.jpg`,
        });
      }
    );
    app.use(syncSphereErrorHandler);

    // 1. Over 1 KB cap -> 413 UPLOAD_FILE_TOO_LARGE
    const oversized = Buffer.concat([VALID_JPEG, Buffer.alloc(2000, 0xaa)]);
    const resTooLarge = await request(app)
      .post('/parties/p1/images')
      .field('imageNumber', '1')
      .attach('image', oversized, {
        filename: 'big.jpg',
        contentType: 'image/jpeg',
      });
    expect(resTooLarge.status).toBe(413);
    expect(resTooLarge.body.error.code).toBe(UPLOAD_ERROR_CODES.TOO_LARGE);

    // 2. Unexpected field name -> 400 UPLOAD_UNEXPECTED_FILE
    const resWrongField = await request(app)
      .post('/parties/p1/images')
      .attach('photo', VALID_JPEG, {
        filename: 'pic.jpg',
        contentType: 'image/jpeg',
      });
    expect(resWrongField.status).toBe(400);
    expect(resWrongField.body.error.code).toBe(
      UPLOAD_ERROR_CODES.UNEXPECTED_FIELD
    );

    // 3. Declared image/jpeg but bytes are PNG -> 415 UPLOAD_CONTENT_MISMATCH
    const resMismatch = await request(app)
      .post('/parties/p1/images')
      .attach('image', VALID_PNG, {
        filename: 'spoofed.jpg',
        contentType: 'image/jpeg',
      });
    expect(resMismatch.status).toBe(415);
    expect(resMismatch.body.error.code).toBe(
      UPLOAD_ERROR_CODES.CONTENT_MISMATCH
    );

    // 4. Declared image/jpeg but bytes are HEIC -> 415 UPLOAD_HEIC_UNSUPPORTED
    const resHeic = await request(app)
      .post('/parties/p1/images')
      .attach('image', HEIC_BUFFER, {
        filename: 'camera.jpg',
        contentType: 'image/jpeg',
      });
    expect(resHeic.status).toBe(415);
    expect(resHeic.body.error.code).toBe(UPLOAD_ERROR_CODES.HEIC_UNSUPPORTED);

    // 5. Valid JPEG with Idempotency-Key -> 201 and replays on duplicate retry
    const valid1 = await request(app)
      .post('/parties/p1/images')
      .set('Idempotency-Key', 'img-key-1')
      .field('imageNumber', '1')
      .attach('image', VALID_JPEG, {
        filename: 'valid.jpg',
        contentType: 'image/jpeg',
      });
    expect(valid1.status).toBe(201);
    expect(uploadsProcessed).toBe(1);

    const validReplay = await request(app)
      .post('/parties/p1/images')
      .set('Idempotency-Key', 'img-key-1')
      .field('imageNumber', '1')
      .attach('image', VALID_JPEG, {
        filename: 'valid.jpg',
        contentType: 'image/jpeg',
      });
    expect(validReplay.status).toBe(201);
    expect(validReplay.headers[IDEMPOTENT_REPLAY_HEADER.toLowerCase()]).toBe(
      'true'
    );
    expect(uploadsProcessed).toBe(1);
  });
});
