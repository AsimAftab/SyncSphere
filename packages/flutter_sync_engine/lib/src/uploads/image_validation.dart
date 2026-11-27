import 'dart:io';

import 'package:http_parser/http_parser.dart';

const Set<String> _kAllowedImageExtensions = <String>{'jpg', 'jpeg', 'png'};

/// Default maximum image size (5 MB), matching the backend Multer cap.
const int kMaxImageBytes = 5 * 1024 * 1024;

/// Recommended max dimension for `image_picker`.
const double kPickerMaxDimension = 2400;

const String kUnsupportedImageMessage =
    'Only JPEG and PNG images are supported.';

String imageTooLargeMessage(int actualBytes, {int maxBytes = kMaxImageBytes}) {
  final mb = (actualBytes / (1024 * 1024)).toStringAsFixed(1);
  final cap = (maxBytes / (1024 * 1024)).toStringAsFixed(0);
  return 'Image too large ($mb MB). Maximum size is $cap MB.';
}

bool isAllowedImageFile(String path) {
  final dotIdx = path.lastIndexOf('.');
  if (dotIdx < 0 || dotIdx == path.length - 1) return false;
  final ext = path.substring(dotIdx + 1).toLowerCase();
  return _kAllowedImageExtensions.contains(ext);
}

Future<int?> imageFileBytes(String path) async {
  try {
    return await File(path).length();
  } on FileSystemException {
    return null;
  }
}

class UnsupportedImageFormatException implements Exception {
  const UnsupportedImageFormatException(this.filename);

  final String filename;

  String get message => kUnsupportedImageMessage;

  @override
  String toString() =>
      'UnsupportedImageFormatException: $message (got "$filename")';
}

/// Maps a filename's extension to the `Content-Type` sent with a multipart
/// upload, throwing [UnsupportedImageFormatException] rather than falling
/// back to `application/octet-stream`.
MediaType imageMediaTypeForFilename(String filename) {
  final dotIdx = filename.lastIndexOf('.');
  final ext = dotIdx >= 0 ? filename.substring(dotIdx + 1).toLowerCase() : '';
  return switch (ext) {
    'jpg' || 'jpeg' => MediaType('image', 'jpeg'),
    'png' => MediaType('image', 'png'),
    _ => throw UnsupportedImageFormatException(filename),
  };
}
