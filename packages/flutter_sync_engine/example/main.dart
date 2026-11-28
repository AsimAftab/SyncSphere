import 'package:dio/dio.dart';
import 'package:sync_sphere_sdk/sync_sphere_sdk.dart';

Future<void> main() async {
  // 1. Initialize the local SQLite/Drift database
  final db = SyncDatabase.memory();
  final dio = Dio(BaseOptions(baseUrl: 'https://api.example.com'));

  // 2. Configure OfflineRecords for a module (e.g. 'collections')
  final collections = OfflineRecords(
    cache: db.lookupCacheDao,
    outbox: db.outboxDao,
    ids: db.pendingUploadsDao,
    listKey: 'collections:list',
    createOperation: 'collections.create',
    updateOperation: 'collections.update',
    currentOwnerUserId: () => 'user-123',
  );

  // 3. Register RecordSyncHandler & SyncService
  final createHandler = RecordSyncHandler(
    operation: 'collections.create',
    records: collections,
    ids: db.pendingUploadsDao,
    outbox: db.outboxDao,
    updateEndpoint: (serverId) => '/collections/$serverId',
    serverRow: (body) => body is Map<String, dynamic> ? body : null,
    onSettled: () {},
  );

  final syncService = SyncService(
    dio: dio,
    outbox: db.outboxDao,
    handlers: <String, MutationHandler>{
      'collections.create': createHandler,
    },
    currentOwnerUserId: () => 'user-123',
  );

  // 4. Queue an offline write (mints `local_<uuid>` and stamps Idempotency-Key)
  final localId = await collections.queueCreate(
    endpoint: '/collections',
    body: <String, dynamic>{'amount': 4500, 'partyId': 'party-1'},
  );
  assert(localId.startsWith(kLocalIdPrefix), 'Expected a local_<uuid> ID');

  // 5. Drain when online
  await syncService.drain();
  await db.close();
}
