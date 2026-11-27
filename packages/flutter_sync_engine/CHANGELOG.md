# Changelog

## 1.0.0

- Initial release of `sync_sphere`.
- Drift/SQLite `MutationOutbox`, `PendingUploads`, `IdRemaps`, `LookupCache`, and `SyncState` tables and DAOs.
- `SyncService` FIFO drain with single-drain mutex, 5-minute claim lease recovery, exponential backoff (`4s * 2^(attempt-1)`), and `Idempotency-Key` header stamping.
- `OfflineRecords` and `RecordSyncHandler` for `local_<uuid>` record creation, unsent write coalescing (`attempts == 0`), `IdRemaps` server ID resolution, and optimistic UI overlays (`overlay<T>`).
- `DurableImageStorage`, `PendingUploadQueue`, and `ImageUploadSyncHandler` for atomic `.part` image persistence, JPEG/PNG magic-byte verification, slot-based upload/remove queueing, and deferred `local_<uuid>` resolution.
- `SyncFailure` structured v1 JSON error encoding and `humanServerMessage` developer-jargon filter.
- `SyncScheduler` and `SyncCenter` Riverpod integration.
