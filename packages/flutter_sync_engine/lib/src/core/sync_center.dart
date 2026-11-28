import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:sync_sphere_sdk/src/core/server_unreachable.dart';
import 'package:sync_sphere_sdk/src/core/sync_logger.dart';
import 'package:sync_sphere_sdk/src/core/sync_scheduler.dart';
import 'package:sync_sphere_sdk/src/db/tables/mutation_outbox_table.dart';

/// Re-fetches what one module keeps on the device for offline use.
class OfflineRefresher {
  const OfflineRefresher(this.name, this.run);

  final String name;
  final Future<bool> Function() run;
}

Future<bool> timedOfflineRefresh(
  OfflineRefresher refresher,
  SyncLogger logger,
) async {
  final watch = Stopwatch()..start();
  try {
    final asked = await refresher.run();
    logger.info(
      'offline refresh: ${refresher.name} ${watch.elapsedMilliseconds} ms'
      '${asked ? '' : ' (skipped)'}',
    );
    return asked;
  } on Object {
    logger.info(
      'offline refresh: ${refresher.name} failed after '
      '${watch.elapsedMilliseconds} ms',
    );
    rethrow;
  }
}

final offlineRefreshersProvider = Provider<List<OfflineRefresher>>(
  (_) => const <OfflineRefresher>[],
);

final lastServerSyncProvider = StreamProvider<DateTime?>((ref) {
  final dao = ref.watch(syncStateDaoProvider);
  if (dao == null) return const Stream<DateTime?>.empty();
  return dao.watch(kServerSyncResource).map((row) => row?.lastSyncedAt);
});

final pendingSyncCountProvider = StreamProvider<int>((ref) {
  final owner = ref.watch(currentOwnerUserIdProvider);
  return ref.watch(outboxDaoProvider).watchPendingCount(ownerUserId: owner);
});

final failedSyncCountProvider = StreamProvider<int>((ref) {
  final owner = ref.watch(currentOwnerUserIdProvider);
  return ref
      .watch(outboxDaoProvider)
      .watchCountWithStatus(OutboxStatus.deadLetter, ownerUserId: owner);
});

enum SyncNowOutcome {
  /// No connection; nothing was tried.
  offline,

  /// Everything queued went out and every module's offline data is fresh.
  done,

  /// Some writes are still waiting, or a module could not refresh.
  partial,
}

/// Coordinates draining the outbox followed by running all registered
/// [OfflineRefresher]s.
class SyncCenter {
  SyncCenter(this._ref);

  final Ref _ref;

  Future<SyncNowOutcome> syncNow() async {
    final results = await _ref.read(connectivityProvider).checkConnectivity();
    if (results.every((r) => r == ConnectivityResult.none)) {
      return SyncNowOutcome.offline;
    }
    final scheduler = _ref.read(syncSchedulerProvider.notifier);
    await scheduler.syncNow();

    var complete = true;
    final logger = _ref.read(syncLoggerProvider);
    final total = Stopwatch()..start();
    for (final refresh in _ref.read(offlineRefreshersProvider)) {
      try {
        await timedOfflineRefresh(refresh, logger);
      } on Object catch (e, st) {
        complete = false;
        if (isServerUnreachable(e)) return SyncNowOutcome.offline;
        logger.warn('An offline refresh failed', error: e, stackTrace: st);
      }
    }
    logger.info('offline refresh: all ${total.elapsedMilliseconds} ms');
    final waiting = _ref.read(syncSchedulerProvider).pendingCount;
    final syncStateDao = _ref.read(syncStateDaoProvider);
    if (complete && syncStateDao != null) {
      await recordServerSync(syncStateDao);
    }
    return complete && waiting == 0
        ? SyncNowOutcome.done
        : SyncNowOutcome.partial;
  }
}

final syncCenterProvider = Provider<SyncCenter>(SyncCenter.new);
