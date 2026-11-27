/// Pluggable logger interface for SyncSphere components.
abstract interface class SyncLogger {
  void debug(String message, {Map<String, Object?>? data});
  void info(String message, {Map<String, Object?>? data});
  void warn(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? data,
  });
  void error(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? data,
  });
}

/// Default no-op logger used when the host application does not inject one.
class NoopSyncLogger implements SyncLogger {
  const NoopSyncLogger();

  @override
  void debug(String message, {Map<String, Object?>? data}) {}

  @override
  void info(String message, {Map<String, Object?>? data}) {}

  @override
  void warn(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? data,
  }) {}

  @override
  void error(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? data,
  }) {}
}
