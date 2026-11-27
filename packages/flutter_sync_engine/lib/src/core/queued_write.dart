import 'dart:math';

/// A record saved offline could not be edited in place: its queued create
/// has already been tried (`attempts > 0`), so the server may hold it under
/// that request's `Idempotency-Key`, and a changed body sent again under the
/// same key would either be answered with the original or rejected with 409.
class QueuedWriteAlreadySendingException implements Exception {
  const QueuedWriteAlreadySendingException();

  @override
  String toString() =>
      'QueuedWriteAlreadySendingException: the queued create was already sent';
}

final Random _uuidRandom = Random.secure();

/// Generates a canonical RFC 4122 v4 UUID suitable for `Idempotency-Key`
/// headers and `local_<uuid>` entity IDs.
String generateUuidV4() {
  final bytes = List<int>.generate(16, (_) => _uuidRandom.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;

  String hex(int byte) => byte.toRadixString(16).padLeft(2, '0');
  final h = bytes.map(hex).toList(growable: false);
  return '${h[0]}${h[1]}${h[2]}${h[3]}-'
      '${h[4]}${h[5]}-'
      '${h[6]}${h[7]}-'
      '${h[8]}${h[9]}-'
      '${h[10]}${h[11]}${h[12]}${h[13]}${h[14]}${h[15]}';
}
