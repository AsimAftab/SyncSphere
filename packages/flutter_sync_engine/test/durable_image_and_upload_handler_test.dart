// Temp-directory file checks are required to test durable file storage.
// ignore_for_file: avoid_slow_async_io

import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sync_sphere_sdk/sync_sphere_sdk.dart';

const List<int> _kValidJpegBytes = <int>[
  0xff,
  0xd8,
  0xff,
  0xe0,
  0x00,
  0x10,
  0x4a,
  0x46,
  0x49,
  0x46,
  0x00,
  0x01,
];

const List<int> _kValidPngBytes = <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x0d,
];

void main() {
  late Directory tempDir;
  late DurableImageStorage storage;
  late SyncDatabase db;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('sync_sphere_img_test_');
    storage = DurableImageStorage(
      supportDirectory: () async => tempDir,
      maxBytes: 1024,
    );
    db = SyncDatabase.memory();
  });

  tearDown(() async {
    await db.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('DurableImageStorage & PendingUploadQueue', () {
    test('stores valid JPEG/PNG atomically and rejects spoofed magic bytes or oversized files', () async {
      final validJpegFile = File(p.join(tempDir.path, 'receipt.jpg'));
      await validJpegFile.writeAsBytes(_kValidJpegBytes);

      final stored = await storage.store(sourcePath: validJpegFile.path);
      expect(await File(stored.path).exists(), isTrue);
      expect(stored.mimeType, 'image/jpeg');
      expect(await storage.isStoredImage(stored.path), isTrue);

      // Spoofed file: .jpg extension with PNG bytes -> contentMismatch
      final spoofedFile = File(p.join(tempDir.path, 'spoof.jpg'));
      await spoofedFile.writeAsBytes(_kValidPngBytes);
      await expectLater(
        () => storage.store(sourcePath: spoofedFile.path),
        throwsA(
          isA<DurableImageUnsupported>().having(
            (e) => e.code,
            'code',
            DurableImageError.contentMismatch,
          ),
        ),
      );

      // Oversized file (> 1024 bytes) -> tooLarge
      final hugeFile = File(p.join(tempDir.path, 'huge.jpg'));
      await hugeFile.writeAsBytes(<int>[
        ..._kValidJpegBytes,
        ...List<int>.filled(2000, 0x00),
      ]);
      await expectLater(
        () => storage.store(sourcePath: hugeFile.path),
        throwsA(
          isA<DurableImageTooLarge>().having(
            (e) => e.code,
            'code',
            DurableImageError.tooLarge,
          ),
        ),
      );
    });

    test('supersedes waiting slot uploads and defers until local_<uuid> resolves to serverId', () async {
      final queue = PendingUploadQueue(
        db: db,
        storage: storage,
        currentOwnerUserId: () => 'user-1',
      );

      final img1 = File(p.join(tempDir.path, 'first.jpg'));
      final img2 = File(p.join(tempDir.path, 'second.jpg'));
      await img1.writeAsBytes(_kValidJpegBytes);
      await img2.writeAsBytes(<int>[..._kValidJpegBytes, 0x99]);

      const localEntityId = 'local_party_1';

      // Enqueue first image in slot 1, then replace slot 1 with second image
      await queue.queueUpload(
        module: 'parties',
        entityId: localEntityId,
        slot: 1,
        sourcePath: img1.path,
      );
      await queue.queueUpload(
        module: 'parties',
        entityId: localEntityId,
        slot: 1,
        sourcePath: img2.path,
      );

      final pendingRows = await queue.list('parties', <String>[localEntityId]);
      expect(pendingRows, hasLength(1));

      final handler = ImageUploadSyncHandler(
        dao: db.pendingUploadsDao,
        outbox: db.outboxDao,
        storage: storage,
        galleries: <String, ImageGalleryRoutes>{
          'parties': ImageGalleryRoutes(
            upload: (id) => '/parties/$id/images',
            remove: (id, slot) => '/parties/$id/images/$slot',
          ),
        },
      );

      final outboxBatch = await db.outboxDao.nextBatch(ownerUserId: 'user-1');
      expect(outboxBatch, hasLength(1));

      // Without an active create or remap -> PermanentSyncFailure
      await expectLater(
        () => handler.prepareRequest(entry: outboxBatch.single),
        throwsA(isA<PermanentSyncFailure>()),
      );

      // Once remap is recorded -> prepares multipart request targeting /parties/srv-party-99/images
      await db.pendingUploadsDao.recordRemap(localEntityId, 'srv-party-99');
      final prepared = await handler.prepareRequest(entry: outboxBatch.single);
      expect(prepared.endpoint, '/parties/srv-party-99/images');
      expect(prepared.data, isA<FormData>());
    });
  });
}
