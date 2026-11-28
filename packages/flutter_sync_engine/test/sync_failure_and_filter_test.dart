import 'package:flutter_test/flutter_test.dart';
import 'package:sync_sphere_sdk/sync_sphere_sdk.dart';

void main() {
  group('SyncFailure & humanServerMessage', () {
    test('encodes and decodes structured v1 failures accurately', () {
      const failure = SyncFailure(
        kind: SyncFailureKind.conflict,
        code: 'IDEMPOTENCY_KEY_REUSED',
        serverMessage: 'This receipt was already submitted.',
        status: 409,
      );

      final encoded = failure.encode();
      final decoded = SyncFailure.decode(encoded);

      expect(decoded.kind, SyncFailureKind.conflict);
      expect(decoded.code, 'IDEMPOTENCY_KEY_REUSED');
      expect(decoded.serverMessage, 'This receipt was already submitted.');
      expect(decoded.status, 409);
      expect(decoded.isRetryable, isFalse);
    });

    test('classifies HTTP status codes and retryability', () {
      expect(SyncFailure.kindForStatus(null), SyncFailureKind.transport);
      expect(SyncFailure.kindForStatus(502), SyncFailureKind.server);
      expect(SyncFailure.kindForStatus(403), SyncFailureKind.permission);
      expect(SyncFailure.kindForStatus(404), SyncFailureKind.notFound);
      expect(SyncFailure.kindForStatus(409), SyncFailureKind.conflict);
      expect(SyncFailure.kindForStatus(422), SyncFailureKind.rejected);

      expect(
        const SyncFailure(kind: SyncFailureKind.transport).isRetryable,
        isTrue,
      );
      expect(
        const SyncFailure(kind: SyncFailureKind.server).isRetryable,
        isTrue,
      );
      expect(
        const SyncFailure(kind: SyncFailureKind.rejected).isRetryable,
        isFalse,
      );
    });

    test('filters technical jargon from legacy prose and server messages', () {
      // Valid human-readable messages pass through
      expect(
        humanServerMessage('Only DRAFT payments can be posted (current: POSTED)'),
        'Only DRAFT payments can be posted (current: POSTED)',
      );
      expect(
        humanServerMessage('Select a customer.'),
        'Select a customer.',
      );

      // Technical identifiers, cuids, UUIDs, camelCase, snake_case, paths, exceptions are rejected
      expect(
        humanServerMessage('Record cmqck1lmg0002rw1lljqlph6u failed'),
        isNull,
      );
      expect(
        humanServerMessage('Invalid purchaseLedgerId supplied'),
        isNull,
      );
      expect(
        humanServerMessage('Missing permission tour-plans:approve'),
        isNull,
      );
      expect(
        humanServerMessage(
          'DioException [bad response]: The request returned an invalid status code of 422.',
        ),
        isNull,
      );
      expect(humanServerMessage('Validation failed'), isNull);

      final legacyDecoded = SyncFailure.decode(
        'ApiException(422): expected string, received undefined',
      );
      expect(legacyDecoded.kind, SyncFailureKind.unknown);
      expect(legacyDecoded.serverMessage, isNull);
    });
  });
}
