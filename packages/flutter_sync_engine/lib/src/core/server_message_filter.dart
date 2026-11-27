/// Decides whether a sentence the *server* wrote may be shown to a person.
///
/// Rejects cuids, UUIDs, camelCase/snake_case identifiers, permission keys,
/// route paths, code punctuation, and raw Zod/Dio/Dart exception strings so
/// developer diagnostics never leak into user-facing sync failure banners.
library;

const Set<String> _placeholders = <String>{
  'validation failed',
  'internal server error',
  'not found',
  'something went wrong on our end',
  'bad request',
  'unauthorized',
  'forbidden',
};

const List<String> _dioProse = <String>[
  'the request returned an invalid status code',
  'the request connection took longer',
  'connecting timed out',
  'http status error',
  'the connection errored',
];

final RegExp _cuid = RegExp(r'\bc[a-z0-9]{20,}\b');

final RegExp _uuid = RegExp(
  r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
  r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b',
);

final RegExp _camelCase = RegExp(r'\b[a-z]+[A-Z][A-Za-z0-9]*\b');

final RegExp _snake = RegExp(r'\b[A-Za-z]+_[A-Za-z0-9_]+\b');

final RegExp _parenPair = RegExp(
  r'\(\s*(?:[a-z]+[A-Z][A-Za-z0-9]*|[a-z]+_[a-z0-9_]+)\s*:\s*[^)]{1,40}\)',
);

final RegExp _permissionKey = RegExp(r'\b[a-z][a-z0-9-]*:[a-z][a-z0-9-]*\b');

final RegExp _pathOrUrl = RegExp(r'://|(?:^|\s)/[a-z0-9]');

final RegExp _codePunctuation = RegExp(r'[`{}\[\]<>]|=>|::|\\n');

const List<String> _zodProse = <String>[
  'expected string',
  'expected number',
  'expected array',
  'expected object',
  'expected date',
  'received undefined',
  'received null',
  'invalid option',
  'invalid uuid',
  'to have >=',
  'to have <=',
];

final RegExp _throwablePrefix = RegExp(
  r'^\s*(?:[A-Z]\w*(?:Exception|Error)|Instance of)\b',
);

final RegExp _subtypeError = RegExp("type '.*' is not a subtype");

/// Whether [sentence] reads as something written for a developer rather than
/// an end user.
bool looksTechnical(String sentence) {
  final trimmed = sentence.trim();
  if (trimmed.isEmpty) return true;

  final normalised =
      trimmed.toLowerCase().replaceAll(RegExp(r'[.!]+$'), '').trim();
  if (_placeholders.contains(normalised)) return true;

  for (final prose in _dioProse) {
    if (normalised.contains(prose)) return true;
  }
  for (final prose in _zodProse) {
    if (normalised.contains(prose)) return true;
  }

  if (trimmed.length > 240) return true;

  return _cuid.hasMatch(trimmed) ||
      _uuid.hasMatch(trimmed) ||
      _camelCase.hasMatch(trimmed) ||
      _snake.hasMatch(trimmed) ||
      _parenPair.hasMatch(trimmed) ||
      _permissionKey.hasMatch(trimmed) ||
      _pathOrUrl.hasMatch(trimmed) ||
      _codePunctuation.hasMatch(trimmed) ||
      _throwablePrefix.hasMatch(trimmed) ||
      _subtypeError.hasMatch(trimmed);
}

/// Returns [raw] if it is suitable for human display, or `null` if it looks
/// technical/empty.
String? humanServerMessage(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  return looksTechnical(trimmed) ? null : trimmed;
}
