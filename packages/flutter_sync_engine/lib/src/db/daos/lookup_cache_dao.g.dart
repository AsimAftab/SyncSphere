// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'lookup_cache_dao.dart';

// ignore_for_file: type=lint
mixin _$LookupCacheDaoMixin on DatabaseAccessor<SyncDatabase> {
  $LookupCacheTable get lookupCache => attachedDatabase.lookupCache;
  LookupCacheDaoManager get managers => LookupCacheDaoManager(this);
}

class LookupCacheDaoManager {
  final _$LookupCacheDaoMixin _db;
  LookupCacheDaoManager(this._db);
  $$LookupCacheTableTableManager get lookupCache =>
      $$LookupCacheTableTableManager(_db.attachedDatabase, _db.lookupCache);
}
