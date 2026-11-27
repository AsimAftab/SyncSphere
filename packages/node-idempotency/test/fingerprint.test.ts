import { describe, expect, it } from 'vitest';
import type { Request } from 'express';
import { fingerprintRequest, stableStringify } from '../src/fingerprint.js';

describe('stableStringify & fingerprintRequest', () => {
  it('produces identical output regardless of object key order and strips undefined', () => {
    const a = { b: 2, a: 1, nested: { y: true, x: 'hello', z: undefined } };
    const b = { a: 1, nested: { x: 'hello', y: true }, b: 2 };
    expect(stableStringify(a)).toBe(stableStringify(b));
  });

  it('produces distinct hashes when method, endpoint, params, query, or body change', () => {
    const baseReq = {
      method: 'POST',
      params: { id: '123' },
      query: {},
      body: { amount: 500, notes: 'Receipt' },
    } as unknown as Request;

    const h1 = fingerprintRequest(baseReq, 'collections.create');
    const h2 = fingerprintRequest(
      {
        ...baseReq,
        body: { notes: 'Receipt', amount: 500 },
      } as unknown as Request,
      'collections.create'
    );
    expect(h1).toBe(h2);

    const diffBody = fingerprintRequest(
      {
        ...baseReq,
        body: { amount: 501, notes: 'Receipt' },
      } as unknown as Request,
      'collections.create'
    );
    expect(diffBody).not.toBe(h1);

    const diffEndpoint = fingerprintRequest(baseReq, 'payments.create');
    expect(diffEndpoint).not.toBe(h1);
  });

  it('hashes uploaded file bytes so different files with the same name produce different fingerprints', () => {
    const reqA = {
      method: 'POST',
      params: { id: 'p1' },
      query: {},
      body: { imageNumber: '1' },
      file: {
        fieldname: 'image',
        originalname: 'photo.jpg',
        size: 4,
        buffer: Buffer.from([0xff, 0xd8, 0xff, 0x01]),
      },
    } as unknown as Request;

    const reqB = {
      method: 'POST',
      params: { id: 'p1' },
      query: {},
      body: { imageNumber: '1' },
      file: {
        fieldname: 'image',
        originalname: 'photo.jpg',
        size: 4,
        buffer: Buffer.from([0xff, 0xd8, 0xff, 0x02]),
      },
    } as unknown as Request;

    expect(fingerprintRequest(reqA, 'parties.uploadImage')).not.toBe(
      fingerprintRequest(reqB, 'parties.uploadImage')
    );
  });
});
