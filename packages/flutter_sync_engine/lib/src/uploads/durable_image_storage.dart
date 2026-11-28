// File metadata and existence checks are required for validating durable
// picker copies before every upload attempt.
// ignore_for_file: avoid_slow_async_io

import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:sync_sphere_sdk/src/uploads/image_validation.dart';

const String kDurableImageDirectory = 'feature_images';

class StoredImage {
  const StoredImage({
    required this.path,
    required this.fileName,
    required this.mimeType,
    required this.sizeBytes,
  });

  final String path;
  final String fileName;
  final String mimeType;
  final int sizeBytes;
}

enum DurableImageError {
  sourceMissing,
  invalidFileName,
  savedMissing,
  tooLarge,
  empty,
  unsupportedFormat,
  contentMismatch,
  outsideStorage,
}

sealed class DurableImageException implements Exception {
  const DurableImageException(this.code, this.message);

  final DurableImageError code;
  final String message;

  @override
  String toString() => message;
}

class DurableImageMissing extends DurableImageException {
  const DurableImageMissing(super.code, super.message);
}

class DurableImageTooLarge extends DurableImageException {
  const DurableImageTooLarge(super.code, super.message, this.sizeBytes);

  final int sizeBytes;
}

class DurableImageUnsupported extends DurableImageException {
  const DurableImageUnsupported(super.code, super.message);
}

class DurableImageStorageViolation extends DurableImageException {
  const DurableImageStorageViolation(super.code, super.message);
}

typedef SupportDirectoryResolver = Future<Directory> Function();

/// Owns durable copies of picked images under application support storage,
/// validating size, extension, and JPEG/PNG magic bytes both before and after
/// an atomic `.part` copy.
class DurableImageStorage {
  DurableImageStorage({
    SupportDirectoryResolver? supportDirectory,
    this.maxBytes = kMaxImageBytes,
  }) : _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  final SupportDirectoryResolver _supportDirectory;
  final int maxBytes;

  static final Random _random = Random();

  Future<StoredImage> store({
    required String sourcePath,
    String? storageKey,
  }) async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw const DurableImageMissing(
        DurableImageError.sourceMissing,
        'The selected image no longer exists on this device.',
      );
    }

    final safeFileName = p.basename(sourcePath.trim());
    if (safeFileName.isEmpty || safeFileName == '.' || safeFileName == '..') {
      throw const DurableImageUnsupported(
        DurableImageError.invalidFileName,
        'The selected image has no valid file name.',
      );
    }

    final type = await _validate(source, fileName: safeFileName);
    final sizeBytes = await source.length();
    final root = await _root(create: true);
    final key = _safeStorageKey(storageKey ?? _newStorageKey());
    final destination = File(p.join(root.path, '$key.${type.extension}'));

    if (p.equals(p.absolute(source.path), p.absolute(destination.path))) {
      return StoredImage(
        path: destination.path,
        fileName: safeFileName,
        mimeType: type.mimeType,
        sizeBytes: sizeBytes,
      );
    }

    final partial = File('${destination.path}.part');
    try {
      if (await partial.exists()) await partial.delete();
      await source.openRead().pipe(partial.openWrite());
      await _validate(partial, fileName: safeFileName);
      await partial.rename(destination.path);
    } on Object {
      if (await partial.exists()) {
        try {
          await partial.delete();
        } on Object {
          // Preserve original copy failure.
        }
      }
      rethrow;
    }

    return StoredImage(
      path: destination.path,
      fileName: safeFileName,
      mimeType: type.mimeType,
      sizeBytes: sizeBytes,
    );
  }

  Future<File> requireStoredFile(String storedPath) async {
    final file = await _ownedFile(storedPath);
    if (!await file.exists()) {
      throw const DurableImageMissing(
        DurableImageError.savedMissing,
        'The saved image is missing.',
      );
    }
    await _validate(file, fileName: p.basename(file.path));
    return file;
  }

  Future<bool> deleteStoredImage(String storedPath) async {
    final file = await _ownedFile(storedPath);
    var deleted = false;
    if (await file.exists()) {
      await file.delete();
      deleted = true;
    }
    final partial = File('${file.path}.part');
    if (await partial.exists()) await partial.delete();
    return deleted;
  }

  Future<bool> isStoredImage(String path) async {
    try {
      await _ownedFile(path);
      return true;
    } on DurableImageStorageViolation {
      return false;
    }
  }

  Future<_ImageType> _validate(File file, {required String fileName}) async {
    final size = await file.length();
    if (size > maxBytes) {
      throw DurableImageTooLarge(
        DurableImageError.tooLarge,
        imageTooLargeMessage(size, maxBytes: maxBytes),
        size,
      );
    }
    if (size == 0) {
      throw const DurableImageUnsupported(
        DurableImageError.empty,
        'The selected image is empty.',
      );
    }

    final expected = _ImageType.fromExtension(p.extension(fileName));
    if (expected == null) {
      throw const DurableImageUnsupported(
        DurableImageError.unsupportedFormat,
        kUnsupportedImageMessage,
      );
    }

    final detected = _ImageType.fromHeader(await _readHeader(file, 8));
    if (detected == null || detected != expected) {
      throw const DurableImageUnsupported(
        DurableImageError.contentMismatch,
        'The image content does not match its JPEG or PNG file type.',
      );
    }
    return detected;
  }

  Future<List<int>> _readHeader(File file, int count) async {
    final handle = await file.open();
    try {
      return await handle.read(count);
    } finally {
      await handle.close();
    }
  }

  Future<Directory> _root({required bool create}) async {
    final support = await _supportDirectory();
    final root = Directory(
      p.normalize(p.absolute(p.join(support.path, kDurableImageDirectory))),
    );
    if (create && !await root.exists()) {
      await root.create(recursive: true);
    }
    return root;
  }

  Future<File> _ownedFile(String storedPath) async {
    final root = await _root(create: false);
    final normalizedRoot = p.normalize(p.absolute(root.path));
    final normalizedPath = p.normalize(p.absolute(storedPath));
    if (!p.equals(p.dirname(normalizedPath), normalizedRoot)) {
      throw const DurableImageStorageViolation(
        DurableImageError.outsideStorage,
        'Refusing to access a file outside durable image storage.',
      );
    }
    return File(normalizedPath);
  }

  static String _newStorageKey() {
    final micros = DateTime.now().microsecondsSinceEpoch;
    final salt = _random.nextInt(1 << 32).toRadixString(16);
    return '${micros}_$salt';
  }

  static String _safeStorageKey(String value) {
    final sanitized = value.trim().replaceAll(RegExp('[^A-Za-z0-9_-]'), '_');
    return sanitized.isEmpty ? _newStorageKey() : sanitized;
  }
}

enum _ImageType {
  jpeg('jpg', 'image/jpeg'),
  png('png', 'image/png');

  const _ImageType(this.extension, this.mimeType);

  final String extension;
  final String mimeType;

  static _ImageType? fromExtension(String extension) {
    return switch (extension.toLowerCase()) {
      '.jpg' || '.jpeg' => _ImageType.jpeg,
      '.png' => _ImageType.png,
      _ => null,
    };
  }

  static _ImageType? fromHeader(List<int> bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xff &&
        bytes[1] == 0xd8 &&
        bytes[2] == 0xff) {
      return _ImageType.jpeg;
    }
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4e &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0d &&
        bytes[5] == 0x0a &&
        bytes[6] == 0x1a &&
        bytes[7] == 0x0a) {
      return _ImageType.png;
    }
    return null;
  }
}
