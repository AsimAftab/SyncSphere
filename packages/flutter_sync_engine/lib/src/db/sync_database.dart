import 'package:drift/drift.dart';
import 'package:drift/native.dart';

import 'package:sync_sphere_sdk/src/db/daos/lookup_cache_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/outbox_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/pending_uploads_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/sync_state_dao.dart';
import 'package:sync_sphere_sdk/src/db/tables/lookup_cache_table.dart';
import 'package:sync_sphere_sdk/src/db/tables/mutation_outbox_table.dart';
import 'package:sync_sphere_sdk/src/db/tables/pending_uploads_table.dart';
import 'package:sync_sphere_sdk/src/db/tables/sync_state_table.dart';

part 'sync_database.g.dart';

/// Standalone Drift database housing SyncSphere's outbox, ID remaps,
/// pending multipart uploads, lookup cache, and sync state tables.
///
/// Apps can either instantiate [SyncDatabase] directly (or via
/// [SyncDatabase.memory()] in tests) or embed the individual table/DAO
/// classes inside their own Drift database.
@DriftDatabase(
  tables: <Type>[
    MutationOutbox,
    PendingUploads,
    IdRemaps,
    LookupCache,
    SyncState,
  ],
  daos: <Type>[
    OutboxDao,
    PendingUploadsDao,
    LookupCacheDao,
    SyncStateDao,
  ],
)
class SyncDatabase extends _$SyncDatabase {
  SyncDatabase(super.e);

  factory SyncDatabase.memory() => SyncDatabase(NativeDatabase.memory());

  @override
  int get schemaVersion => 1;
}
