import 'package:drift/drift.dart';

/// Key/JSON store for offline record lists, lookup tables, and sync failure
/// logs per module.
@DataClassName('LookupCacheRow')
class LookupCache extends Table {
  TextColumn get cacheKey => text()();
  TextColumn get json => text()();
  DateTimeColumn get fetchedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{cacheKey};
}
