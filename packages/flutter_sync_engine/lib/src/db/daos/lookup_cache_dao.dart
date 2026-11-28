import 'dart:convert';

import 'package:drift/drift.dart';

import 'package:sync_sphere_sdk/src/core/server_unreachable.dart';
import 'package:sync_sphere_sdk/src/db/sync_database.dart';
import 'package:sync_sphere_sdk/src/db/tables/lookup_cache_table.dart';

part 'lookup_cache_dao.g.dart';

@DriftAccessor(tables: <Type>[LookupCache])
class LookupCacheDao extends DatabaseAccessor<SyncDatabase>
    with _$LookupCacheDaoMixin {
  LookupCacheDao(super.db);

  /// Replaces whatever was cached under [key] with [value] (JSON-encodable).
  Future<void> put(String key, Object? value, {DateTime? at}) {
    return into(lookupCache).insertOnConflictUpdate(
      LookupCacheCompanion.insert(
        cacheKey: key,
        json: jsonEncode(value),
        fetchedAt: at ?? DateTime.now(),
      ),
    );
  }

  /// The decoded value cached under [key], or null when nothing is.
  Future<Object?> read(String key) async {
    final row = await (select(lookupCache)
          ..where((c) => c.cacheKey.equals(key)))
        .getSingleOrNull();
    return row == null ? null : jsonDecode(row.json);
  }

  /// The decoded value cached under [key] with when it was fetched, or null.
  Future<({Object? value, DateTime fetchedAt})?> readEntry(String key) async {
    final row = await (select(lookupCache)
          ..where((c) => c.cacheKey.equals(key)))
        .getSingleOrNull();
    if (row == null) return null;
    return (value: jsonDecode(row.json), fetchedAt: row.fetchedAt);
  }

  /// A cached list of strings, or null when nothing (or something else) is.
  Future<List<String>?> readStrings(String key) async {
    final value = await read(key);
    if (value is! List) return null;
    return value.whereType<String>().toList(growable: false);
  }

  /// [put] for every entry of [values], in one batch.
  Future<void> putAll(Map<String, Object?> values, {DateTime? at}) {
    final now = at ?? DateTime.now();
    return batch((b) {
      b.insertAllOnConflictUpdate(lookupCache, <LookupCacheCompanion>[
        for (final e in values.entries)
          LookupCacheCompanion.insert(
            cacheKey: e.key,
            json: jsonEncode(e.value),
            fetchedAt: now,
          ),
      ]);
    });
  }

  /// Keys cached under [prefix].
  Future<List<String>> keysStartingWith(String prefix) async {
    final keys = await (selectOnly(lookupCache)
          ..addColumns(<Expression<Object>>[lookupCache.cacheKey]))
        .map((r) => r.read(lookupCache.cacheKey)!)
        .get();
    return keys.where((k) => k.startsWith(prefix)).toList(growable: false);
  }

  Future<void> remove(String key) =>
      (delete(lookupCache)..where((c) => c.cacheKey.equals(key))).go();

  Future<int> deleteAll() => delete(lookupCache).go();
}

/// Reads a list of strings through [cache]: calls [fetch] first and persists
/// the result; if the server is unreachable, falls back to the cached copy.
Future<List<String>> readThroughStrings(
  LookupCacheDao cache,
  String key,
  Future<List<String>> Function() fetch,
) async {
  try {
    final fresh = await fetch();
    await cache.put(key, fresh);
    return fresh;
  } on Object catch (e) {
    if (!isServerUnreachable(e)) rethrow;
    final cached = await cache.readStrings(key);
    if (cached == null) rethrow;
    return cached;
  }
}
