import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// Keeps only the initialization data and first two segments of each rendition.
/// Callers must check playback permission before accessing this private cache.
class VideoSegmentCache {
  VideoSegmentCache({
    Future<Directory> Function()? directory,
    this.maxBytes = 96 * 1024 * 1024,
    this.maxEntryBytes = maxSegmentBytes,
    this.maxAge = const Duration(days: 7),
  }) : _directory = directory ?? _privateDirectory;

  static final shared = VideoSegmentCache();
  static final originalPhotos = VideoSegmentCache(
    directory: () => _privateDirectory('clara_original_photos_v1'),
    maxBytes: 256 * 1024 * 1024,
    maxEntryBytes: 32 * 1024 * 1024,
  );
  static const maxSegmentBytes = 4 * 1024 * 1024;
  static const _maxEntries = 512;
  static final _startupSegment = RegExp(
    r'/(?:init(?:_[0-9]+)?\.mp4|segment-0000[01]\.m4s)$',
  );

  final Future<Directory> Function() _directory;
  final int maxBytes;
  final Duration maxAge;
  final int maxEntryBytes;
  late final Future<Directory> _root = _directory();
  Future<void> _tail = Future.value();
  Map<String, FileStat>? _entries;
  int _generation = 0;

  int get generation => _generation;

  static bool eligible(String path) => _startupSegment.hasMatch(path);

  static Future<Directory> _privateDirectory([
    String name = 'clara_hls_startup_v1',
  ]) async {
    const storage = MethodChannel('clara/storage');
    final directory = await storage.invokeMethod<String>('getAppCacheDir');
    if (directory == null || directory.isEmpty) {
      throw const FileSystemException('无法访问视频缓存目录');
    }
    return Directory('$directory/$name');
  }

  String _fileKey(String scope, String asset) {
    final encoded = base64Url.encode(utf8.encode(jsonEncode([scope, asset])));
    return [
      for (var i = 0; i < encoded.length; i += 120)
        encoded.substring(i, (i + 120).clamp(0, encoded.length)),
    ].join('/');
  }

  Future<Uint8List?> read(String scope, String asset, int generation) =>
      _optional((root) async {
        if (generation != _generation) return null;
        final file = File('${root.path}/${_fileKey(scope, asset)}.chunk');
        final stat = await file.stat();
        if (stat.type != FileSystemEntityType.file) return null;
        final now = DateTime.now();
        if (stat.size < 1 ||
            stat.size > maxEntryBytes ||
            now.difference(stat.modified) >= maxAge) {
          await _deleteEntry(root, file);
          _entries?.remove(file.path);
          return null;
        }
        final bytes = await file.readAsBytes();
        if (bytes.length != stat.size || generation != _generation) return null;
        await file.setLastModified(now);
        if (_entries != null) _entries![file.path] = await file.stat();
        return bytes;
      });

  Future<void> write(
    String scope,
    String asset,
    Uint8List bytes,
    int generation,
  ) async {
    if (bytes.isEmpty ||
        bytes.length > maxEntryBytes ||
        bytes.length > maxBytes) {
      return;
    }
    await _optional<void>((root) async {
      if (generation != _generation) return;
      final entries = await _index(root);
      final file = File('${root.path}/${_fileKey(scope, asset)}.chunk');
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.tmp');
      try {
        await temp.writeAsBytes(bytes);
        if (generation != _generation) return;
        await temp.rename(file.path);
        entries[file.path] = await file.stat();
        await _prune(root, entries);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    });
  }

  Future<int> sizeBytes() => _withDisk((root) async {
    _entries = null;
    return _prune(root, await _index(root));
  });

  Future<void> clear() {
    _generation++;
    return _withDisk((root) async {
      if (await root.exists()) await root.delete(recursive: true);
      _entries = null;
    });
  }

  Future<T> _withDisk<T>(Future<T> Function(Directory) action) {
    final result = _tail.then((_) async => action(await _root));
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<T?> _optional<T>(Future<T?> Function(Directory) action) async {
    try {
      return await _withDisk(action);
    } on FileSystemException {
      return null;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<Map<String, FileStat>> _index(Directory root) async {
    if (_entries case final existing?) return existing;
    final entries = <String, FileStat>{};
    if (await root.exists()) {
      await for (final entity in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        if (entity.path.endsWith('.tmp')) {
          await entity.delete();
        } else if (entity.path.endsWith('.chunk')) {
          final stat = await entity.stat();
          if (stat.type == FileSystemEntityType.file) {
            entries[entity.path] = stat;
          }
        }
      }
    }
    return _entries = entries;
  }

  Future<int> _prune(Directory root, Map<String, FileStat> entries) async {
    var size = entries.values.fold(0, (sum, stat) => sum + stat.size);
    final cutoff = DateTime.now().subtract(maxAge);
    final oldest = entries.entries.toList()
      ..sort(
        (left, right) => left.value.modified.compareTo(right.value.modified),
      );
    for (final entry in oldest) {
      if (size <= maxBytes &&
          entries.length <= _maxEntries &&
          !entry.value.modified.isBefore(cutoff)) {
        break;
      }
      await _deleteEntry(root, File(entry.key));
      entries.remove(entry.key);
      size -= entry.value.size;
    }
    return size;
  }

  Future<void> _deleteEntry(Directory root, File file) async {
    if (await file.exists()) await file.delete();
    var parent = file.parent;
    while (parent.path != root.path &&
        await parent.exists() &&
        await parent.list().isEmpty) {
      await parent.delete();
      parent = parent.parent;
    }
  }
}
