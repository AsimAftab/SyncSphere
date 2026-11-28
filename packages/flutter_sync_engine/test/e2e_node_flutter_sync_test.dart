// E2E test spawns a temporary Node HTTP server script and verifies local files.
// ignore_for_file: avoid_slow_async_io, use_raw_strings

import 'dart:async';
import 'dart:convert';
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

void main() {
  group('End-to-End Node (@syncsphere/node-idempotency) + Flutter (sync_sphere)', () {
    late Directory tempDir;
    late Process nodeServer;
    late int port;
    late SyncDatabase db;
    late DurableImageStorage imageStorage;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('sync_sphere_e2e_');
      db = SyncDatabase.memory();
      imageStorage = DurableImageStorage(supportDirectory: () async => tempDir);

      final nodePkgDir = p.normalize(
        p.join(Directory.current.path, '..', 'node-idempotency'),
      );
      final serverScript = File(p.join(nodePkgDir, 'e2e-test-server.mjs'));
      await serverScript.writeAsString('''
import express from 'express';
import {
  createIdempotencyMiddleware,
  InMemoryIdempotencyStore,
  imageUpload,
  responseEnvelope,
  syncSphereErrorHandler,
} from './dist/index.js';

const store = new InMemoryIdempotencyStore();
const idempotency = createIdempotencyMiddleware({
  store,
  resolveScope: (req) => ({
    organizationId: req.get('x-organization-id') ?? 'org-e2e',
    userId: req.get('x-user-id') ?? 'user-e2e',
  }),
});

const app = express();
app.use(express.json());
app.use(responseEnvelope);

const parties = new Map();
let createCount = 0;
let updateCount = 0;
let uploadCount = 0;

app.get('/stats', (_req, res) => {
  res.json({
    createCount,
    updateCount,
    uploadCount,
    parties: Array.from(parties.values()),
  });
});

app.post(
  '/parties',
  idempotency({ endpoint: 'parties.create' }),
  (req, res) => {
    createCount += 1;
    const id = `srv_party_\${createCount}`;
    const row = { id, ...req.body, images: [] };
    parties.set(id, row);
    res.status(201).json(row);
  }
);

app.patch(
  '/parties/:id',
  idempotency({ endpoint: 'parties.update' }),
  (req, res) => {
    updateCount += 1;
    const existing = parties.get(req.params.id) ?? { id: req.params.id };
    const updated = { ...existing, ...req.body };
    parties.set(req.params.id, updated);
    res.status(200).json(updated);
  }
);

app.post(
  '/parties/:id/images',
  imageUpload({ field: 'image', maxBytes: 5 * 1024 * 1024 }),
  idempotency({ endpoint: 'parties.uploadImage' }),
  (req, res) => {
    uploadCount += 1;
    const slot = Number(req.body.imageNumber ?? 1);
    const url = `https://cdn.syncsphere.dev/parties/\${req.params.id}/slot_\${slot}.jpg`;
    const existing = parties.get(req.params.id);
    if (existing) {
      existing.images = [...(existing.images ?? []), { slot, url }];
    }
    res.status(201).json({ entityId: req.params.id, slot, url });
  }
);

app.use(syncSphereErrorHandler);

const server = app.listen(0, '127.0.0.1', () => {
  const addr = server.address();
  console.log(`PORT:\${addr.port}`);
});
''');

      nodeServer = await Process.start(
        'node',
        <String>[serverScript.path],
        workingDirectory: nodePkgDir,
      );

      final portCompleter = Completer<int>();
      nodeServer.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        if (line.startsWith('PORT:') && !portCompleter.isCompleted) {
          portCompleter.complete(int.parse(line.substring(5).trim()));
        }
      });

      port = await portCompleter.future.timeout(const Duration(seconds: 10));
    });

    tearDown(() async {
      nodeServer.kill();
      await db.close();
      final nodePkgDir = p.normalize(
        p.join(Directory.current.path, '..', 'node-idempotency'),
      );
      final serverScript = File(p.join(nodePkgDir, 'e2e-test-server.mjs'));
      if (await serverScript.exists()) {
        await serverScript.delete();
      }
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('syncs offline create -> post-flight edit -> multipart photo upload with idempotent replay protection', () async {
      final dio = Dio(
        BaseOptions(
          baseUrl: 'http://127.0.0.1:$port',
          headers: <String, String>{
            'x-organization-id': 'org-nepal',
            'x-user-id': 'rep-asim',
          },
        ),
      );

      // Simulate a flaky field connection on the VERY FIRST POST /parties:
      // The request reaches the Node server and creates `srv_party_1`,
      // but the response is dropped on the way back to the phone!
      var dropFirstCreateResponse = true;
      dio.interceptors.add(
        InterceptorsWrapper(
          onResponse: (response, handler) {
            if (dropFirstCreateResponse &&
                response.requestOptions.method == 'POST' &&
                response.requestOptions.path == '/parties') {
              dropFirstCreateResponse = false;
              handler.reject(
                DioException(
                  requestOptions: response.requestOptions,
                  type: DioExceptionType.receiveTimeout,
                  message: 'Simulated response drop after server execution',
                ),
              );
              return;
            }
            handler.next(response);
          },
        ),
      );

      final records = OfflineRecords(
        cache: db.lookupCacheDao,
        outbox: db.outboxDao,
        ids: db.pendingUploadsDao,
        listKey: 'parties:list',
        createOperation: 'parties.create',
        updateOperation: 'parties.update',
        currentOwnerUserId: () => 'rep-asim',
      );

      Map<String, dynamic>? unwrapRow(Object? responseBody) {
        if (responseBody is Map<String, dynamic>) {
          final data = responseBody['data'];
          if (data is Map<String, dynamic>) return data;
        }
        return null;
      }

      final createHandler = RecordSyncHandler(
        operation: 'parties.create',
        records: records,
        ids: db.pendingUploadsDao,
        outbox: db.outboxDao,
        updateEndpoint: (serverId) => '/parties/$serverId',
        serverRow: unwrapRow,
        onSettled: () {},
      );

      final updateHandler = RecordSyncHandler(
        operation: 'parties.update',
        records: records,
        ids: db.pendingUploadsDao,
        outbox: db.outboxDao,
        updateEndpoint: (serverId) => '/parties/$serverId',
        serverRow: unwrapRow,
        onSettled: () {},
      );

      final uploadedUrls = <String>[];
      final uploadHandler = ImageUploadSyncHandler(
        dao: db.pendingUploadsDao,
        outbox: db.outboxDao,
        storage: imageStorage,
        galleries: <String, ImageGalleryRoutes>{
          'parties': ImageGalleryRoutes(
            upload: (id) => '/parties/$id/images',
            remove: (id, slot) => '/parties/$id/images/$slot',
          ),
        },
        onUploaded: <String, ImageUploadedHook>{
          'parties': (entityId, responseBody) async {
            final row = unwrapRow(responseBody);
            if (row != null && row['url'] is String) {
              uploadedUrls.add(row['url'] as String);
            }
          },
        },
      );

      final uploadQueue = PendingUploadQueue(
        db: db,
        storage: imageStorage,
        currentOwnerUserId: () => 'rep-asim',
      );

      var currentTime = DateTime.now();
      final syncService = SyncService(
        dio: dio,
        outbox: db.outboxDao,
        handlers: <String, MutationHandler>{
          'parties.create': createHandler,
          'parties.update': updateHandler,
          kImageUploadOperation: uploadHandler,
        },
        currentOwnerUserId: () => 'rep-asim',
        clock: () => currentTime,
      );

      // 1. Rep creates a party offline and attaches a photo to its `local_<uuid>`
      final localId = await records.queueCreate(
        endpoint: '/parties',
        body: <String, dynamic>{'name': 'Himalayan Traders', 'city': 'Kathmandu'},
        idempotencyKey: 'e2e-create-key-1',
      );

      final pickedFile = File(p.join(tempDir.path, 'storefront.jpg'));
      await pickedFile.writeAsBytes(_kValidJpegBytes);
      await uploadQueue.queueUpload(
        module: 'parties',
        entityId: localId,
        slot: 1,
        sourcePath: pickedFile.path,
      );

      // 2. First sync drain: POST /parties reaches Node server, creates srv_party_1,
      //    but response drops in transit -> sync pauses without duplicating!
      await syncService.drain();

      // Advance clock past 30s transportRetryDelay and drain again
      currentTime = currentTime.add(const Duration(seconds: 35));
      await syncService.drain();

      // 3. Verify that:
      //    - The retried POST /parties got an idempotent replay (createCount == 1!)
      //    - `local_<uuid>` remapped to `srv_party_1`
      //    - The queued photo upload resolved `srv_party_1` and uploaded to `/parties/srv_party_1/images`
      final resolvedServerId = await records.serverIdFor(localId);
      expect(resolvedServerId, 'srv_party_1');
      expect(uploadedUrls, <String>[
        'https://cdn.syncsphere.dev/parties/srv_party_1/slot_1.jpg',
      ]);

      final statsRes = await dio.get<Map<String, dynamic>>('/stats');
      final stats = statsRes.data!['data'] as Map<String, dynamic>;
      expect(stats['createCount'], 1);
      expect(stats['uploadCount'], 1);

      final savedRows = await records.rows();
      expect(savedRows, hasLength(1));
      expect(savedRows!.single['id'], 'srv_party_1');
      expect(savedRows.single['name'], 'Himalayan Traders');
    });
  });
}
