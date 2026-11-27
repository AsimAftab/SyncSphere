# Changelog

## 1.0.0

- Initial release of `@syncsphere/node-idempotency`.
- Express `Idempotency-Key` reservation, replay (`Idempotent-Replay: true`), and `IN_PROGRESS` lease management (`LEASE_MS = 60s`) with optimistic compare-and-set takeover.
- Deterministic SHA-256 request & multipart file buffer fingerprinting (`409 IDEMPOTENCY_KEY_REUSED` on payload mismatch).
- Multi-tenant / user-scoped key isolation (`organizationId`, `userId`, `method`, `endpoint`, `key`).
- Fail-open degradation when the backing store is unreachable.
- Built-in `InMemoryIdempotencyStore` and `PrismaIdempotencyStore` + drop-in `prisma/idempotency.prisma` schema.
- Multipart upload hardening (`imageUpload`, `documentUpload`, JPEG/PNG/PDF/HEIC magic-byte sniffing, and `413`/`400`/`415` Multer error mapping).
