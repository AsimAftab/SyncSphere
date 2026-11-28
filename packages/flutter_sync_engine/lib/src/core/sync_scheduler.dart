import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:sync_sphere_sdk/src/core/mutation_handler.dart';
import 'package:sync_sphere_sdk/src/core/sync_logger.dart';
import 'package:sync_sphere_sdk/src/core/sync_service.dart';
import 'package:sync_sphere_sdk/src/core/sync_status.dart';
import 'package:sync_sphere_sdk/src/db/daos/outbox_dao.dart';
import 'package:sync_sphere_sdk/src/db/daos/sync_state_dao.dart';
import 'package:sync_sphere_sdk/src/db/sync_database.dart';

const Duration kDefaultSyncTickInterval = Duration(seconds: 30);
const String kServerSyncResource = 'server';

/// Writes [at] (or `DateTime.now()`) as the last successful exchange with the
/// server in [SyncStateDao].
Future<void> recordServerSync(SyncStateDao dao, {DateTime? at}) {
  return dao.upsert(
    SyncStateCompanion(
      resource: const Value<String>(kServerSyncResource),
      lastSyncedAt: Value<DateTime?>(at ?? DateTime.now()),
    ),
  );
}

final connectivityProvider = Provider<Connectivity>((_) => Connectivity());

final syncLoggerProvider = Provider<SyncLogger>((_) => const NoopSyncLogger());

final currentOwnerUserIdProvider = Provider<String?>((_) => null);

final outboxDaoProvider = Provider<OutboxDao>(
  (_) => throw UnimplementedError(
    'Override outboxDaoProvider with your SyncDatabase.outboxDao instance',
  ),
);

final syncStateDaoProvider = Provider<SyncStateDao?>((_) => null);

final mutationHandlersProvider = Provider<Map<String, MutationHandler>>(
  (_) => <String, MutationHandler>{},
);

final syncServiceProvider = Provider<SyncService>(
  (_) => throw UnimplementedError(
    'Override syncServiceProvider with your configured SyncService instance',
  ),
);

/// Reactive Riverpod [Notifier] that watches connectivity transitions,
/// pending outbox counts, and a periodic timer to drain queued writes
/// automatically.
class SyncScheduler extends Notifier<SyncStatus> {
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  late Stream<int> _pendingStream;
  StreamSubscription<int>? _pendingSub;
  Timer? _ticker;
  bool _wasOffline = false;

  @override
  SyncStatus build() {
    final connectivity = ref.watch(connectivityProvider);
    final outbox = ref.watch(outboxDaoProvider);
    final ownerUserId = ref.watch(currentOwnerUserIdProvider);

    _pendingStream = outbox.watchPendingCount(ownerUserId: ownerUserId);
    _pendingSub = _pendingStream.listen((count) {
      if (state.pendingCount != count) {
        state = SyncStatus(
          phase: state.phase,
          pendingCount: count,
          lastError: state.lastError,
          lastSyncedAt: state.lastSyncedAt,
        );
      }
    });

    _connectivitySub = connectivity.onConnectivityChanged.listen(
      _handleConnectivityChange,
    );

    _ticker = Timer.periodic(kDefaultSyncTickInterval, (_) {
      unawaited(syncNow());
    });

    Future<void>.microtask(_recoverAndSync);

    ref.onDispose(() {
      _connectivitySub?.cancel();
      _pendingSub?.cancel();
      _ticker?.cancel();
    });

    return const SyncStatus.idle();
  }

  Future<void> _recoverAndSync() async {
    await ref.read(syncServiceProvider).recoverExpiredClaims();
    await syncNow();
  }

  void _handleConnectivityChange(List<ConnectivityResult> results) {
    final hasNetwork = results.any((r) => r != ConnectivityResult.none);
    final logger = ref.read(syncLoggerProvider);

    if (!hasNetwork) {
      _wasOffline = true;
      logger.info('Connectivity lost — sync paused');
      return;
    }

    if (_wasOffline) {
      _wasOffline = false;
      logger.info('Connectivity restored — draining outbox');
      unawaited(syncNow());
    }
  }

  /// Manually triggered sync — also called periodically and on connectivity
  /// restore. No-ops if a drain is already running.
  Future<void> syncNow() async {
    if (state.phase == SyncPhase.syncing) return;
    final connectivity =
        await ref.read(connectivityProvider).checkConnectivity();
    final hasNetwork = connectivity.any(
      (result) => result != ConnectivityResult.none,
    );
    if (!hasNetwork) {
      _wasOffline = true;
      return;
    }
    _wasOffline = false;
    final hadWork = state.pendingCount > 0;
    state = SyncStatus.syncing(pending: state.pendingCount);
    final result = await ref.read(syncServiceProvider).drain();
    state = result;
    final syncedAt = result.lastSyncedAt;
    final syncStateDao = ref.read(syncStateDaoProvider);
    if (hadWork && syncedAt != null && syncStateDao != null) {
      await recordServerSync(syncStateDao, at: syncedAt);
    }
  }
}

final syncSchedulerProvider = NotifierProvider<SyncScheduler, SyncStatus>(
  SyncScheduler.new,
);
