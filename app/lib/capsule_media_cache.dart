import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

import 'api.dart';

class CapsuleMediaPreview {
  const CapsuleMediaPreview({
    this.isVideo = false,
    this.isSupported = true,
    this.thumbnail,
  });

  final bool isVideo;
  final bool isSupported;
  final Uint8List? thumbnail;
}

typedef _DiskEntry = ({File file, int bytes, DateTime lastUsed});

/// Stores small previews and video markers in the private, reclaimable cache.
/// Original media and offline edits live outside this directory.
class CapsuleMediaCache {
  CapsuleMediaCache({
    Future<Directory> Function()? directory,
    this.maxBytes = 64 * 1024 * 1024,
    this.maxEntries = 1500,
    this.maxAge = const Duration(days: 30),
  }) : _directory = directory ?? _privateDirectory;

  static final shared = CapsuleMediaCache();

  static const _pendingPosterMarker = 3;
  static const _videoPosterMarker = 4;
  static const _posterRetryAfter = Duration(seconds: 30);
  static const _posterLimit = 512 * 1024;
  static const _imageMarker = 2;
  static const _previewEdge = 288;
  static const _sourceLimit = 16 * 1024 * 1024;
  static const _maxConcurrentFetches = 4;
  static const _timeout = Duration(seconds: 60);
  static const _thumbnailHeader = [
    _imageMarker,
    137,
    80,
    78,
    71,
    13,
    10,
    26,
    10,
  ];

  final int maxBytes;
  final int maxEntries;
  final Duration maxAge;
  final Future<Directory> Function() _directory;
  final Map<String, Future<CapsuleMediaPreview>> _inFlight = {};
  final List<Completer<void>> _waiting = [];
  Map<String, _DiskEntry>? _entries;
  Future<void> _diskTail = Future.value();
  int _running = 0;
  int _generation = 0;

  static Future<Directory> _privateDirectory() async {
    const channel = MethodChannel('clara/storage');
    final cachePath = await channel.invokeMethod<String>('getAppCacheDir');
    if (cachePath == null || cachePath.isEmpty) {
      throw const FileSystemException('无法访问应用缓存');
    }
    return Directory('$cachePath/clara_capsule_media_v1');
  }

  Future<CapsuleMediaPreview> load({
    required String scope,
    required ClaraApi api,
    required String mediaId,
  }) {
    final encoded = base64Url.encode(utf8.encode(jsonEncode([scope, mediaId])));
    // Keep each filesystem component below the Android filename limit.
    final segments = [
      for (var start = 0; start < encoded.length; start += 120)
        encoded.substring(start, math.min(start + 120, encoded.length)),
    ];
    final key = '${segments.join('/')}.preview';
    final generation = _generation;
    return _inFlight.putIfAbsent(
      key,
      () => _load(key, generation, api, mediaId).whenComplete(() {
        if (generation == _generation) _inFlight.remove(key);
      }),
    );
  }

  Future<CapsuleMediaPreview> _load(
    String key,
    int generation,
    ClaraApi api,
    String mediaId,
  ) async {
    final cached = await _withOptionalDisk((root) => _read(root, key));
    if (cached != null && generation == _generation) return cached;
    final preview = await _fetchQueued(api, mediaId);
    if (generation == _generation &&
        (preview.isVideo || preview.thumbnail != null)) {
      await _withOptionalDisk((root) async {
        if (generation == _generation) await _write(root, key, preview);
      });
    }
    return preview;
  }

  Future<int> sizeBytes() => _withDisk((root) async {
    // Android can independently reclaim files in the app cache directory.
    _entries = null;
    final entries = await _diskEntries(root);
    await _prune(root, entries);
    return entries.values.fold<int>(0, (total, entry) => total + entry.bytes);
  });

  Future<void> clear() {
    _generation++;
    _inFlight.clear();
    return _withDisk((root) async {
      if (await root.exists()) await root.delete(recursive: true);
      _entries = null;
    });
  }

  Future<T> _withDisk<T>(Future<T> Function(Directory) action) {
    final result = _diskTail.then((_) async => action(await _directory()));
    _diskTail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<T?> _withOptionalDisk<T>(Future<T?> Function(Directory) action) async {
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

  Future<Map<String, _DiskEntry>> _diskEntries(Directory root) async {
    if (_entries case final entries?) return entries;
    final entries = <String, _DiskEntry>{};
    if (await root.exists()) {
      await for (final entity in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        if (entity.path.endsWith('.tmp')) {
          await entity.delete();
          continue;
        }
        if (!entity.path.endsWith('.preview')) continue;
        final stat = await entity.stat();
        if (stat.type == FileSystemEntityType.file) {
          entries[entity.path] = (
            file: entity,
            bytes: stat.size,
            lastUsed: stat.modified,
          );
        }
      }
    }
    await _prune(root, entries);
    return _entries = entries;
  }

  Future<CapsuleMediaPreview?> _read(Directory root, String key) async {
    final entries = await _diskEntries(root);
    final path = '${root.path}/$key';
    final entry = entries[path];
    if (entry == null) return null;
    final now = DateTime.now();
    if (now.difference(entry.lastUsed) > maxAge || entry.bytes > maxBytes) {
      await _delete(root, entries, entry);
      return null;
    }
    if (!await entry.file.exists()) {
      entries.remove(path);
      return null;
    }
    final data = await entry.file.readAsBytes();
    final CapsuleMediaPreview? preview;
    if (data.length == 1 && data.first == _pendingPosterMarker) {
      if (now.difference(entry.lastUsed) < _posterRetryAfter) {
        return const CapsuleMediaPreview(isVideo: true);
      }
      await _delete(root, entries, entry);
      return null;
    } else if (data.length > 3 &&
        data.first == _videoPosterMarker &&
        data[1] == 0xff &&
        data[2] == 0xd8) {
      preview = CapsuleMediaPreview(
        isVideo: true,
        thumbnail: Uint8List.sublistView(data, 1),
      );
    } else if (data.length > _thumbnailHeader.length &&
        _thumbnailHeader.indexed.every((part) => data[part.$1] == part.$2)) {
      preview = CapsuleMediaPreview(thumbnail: Uint8List.sublistView(data, 1));
    } else {
      await _delete(root, entries, entry);
      return null;
    }
    await entry.file.setLastModified(now);
    entries[path] = (file: entry.file, bytes: data.length, lastUsed: now);
    return preview;
  }

  Future<void> _write(
    Directory root,
    String key,
    CapsuleMediaPreview preview,
  ) async {
    final thumbnail = preview.thumbnail;
    final data = thumbnail == null
        ? Uint8List.fromList([_pendingPosterMarker])
        : (Uint8List(1 + thumbnail.length)
            ..[0] = preview.isVideo ? _videoPosterMarker : _imageMarker
            ..setAll(1, thumbnail));
    if (data.length > maxBytes || maxEntries < 1) return;
    final entries = await _diskEntries(root);
    final file = File('${root.path}/$key');
    final previous = entries[file.path];
    if (previous != null) await _delete(root, entries, previous);
    await _prune(root, entries, incomingBytes: data.length);
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    try {
      await temp.writeAsBytes(data);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
    entries[file.path] = (
      file: file,
      bytes: data.length,
      lastUsed: DateTime.now(),
    );
  }

  Future<void> _prune(
    Directory root,
    Map<String, _DiskEntry> entries, {
    int incomingBytes = 0,
  }) async {
    final cutoff = DateTime.now().subtract(maxAge);
    final ordered = entries.values.toList()
      ..sort((a, b) => a.lastUsed.compareTo(b.lastUsed));
    var bytes = ordered.fold<int>(
      incomingBytes,
      (sum, item) => sum + item.bytes,
    );
    final incomingEntries = incomingBytes > 0 ? 1 : 0;
    for (final entry in ordered) {
      if (entry.lastUsed.isAfter(cutoff) &&
          bytes <= maxBytes &&
          entries.length + incomingEntries <= maxEntries) {
        break;
      }
      await _delete(root, entries, entry);
      bytes -= entry.bytes;
    }
  }

  Future<void> _delete(
    Directory root,
    Map<String, _DiskEntry> entries,
    _DiskEntry entry,
  ) async {
    if (await entry.file.exists()) await entry.file.delete();
    entries.remove(entry.file.path);
    var parent = entry.file.parent;
    while (parent.path != root.path &&
        await parent.exists() &&
        await parent.list().isEmpty) {
      await parent.delete();
      parent = parent.parent;
    }
  }

  Future<CapsuleMediaPreview> _fetchQueued(ClaraApi api, String mediaId) async {
    if (_running == _maxConcurrentFetches) {
      final slot = Completer<void>();
      _waiting.add(slot);
      await slot.future;
    } else {
      _running++;
    }
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      return await _fetch(client, api, mediaId).timeout(_timeout);
    } finally {
      client.close(force: true);
      if (_waiting.isEmpty) {
        _running--;
      } else {
        _waiting.removeAt(0).complete();
      }
    }
  }

  Future<CapsuleMediaPreview> _fetch(
    HttpClient client,
    ClaraApi api,
    String mediaId,
  ) async {
    final uri = Uri.parse(
      '${api.baseUrl}/media/${Uri.encodeComponent(mediaId)}',
    );
    Future<HttpClientResponse> read(Uri target, String method) async {
      final request = await client.openUrl(method, target);
      request.followRedirects = false;
      api.mediaHeaders.forEach(request.headers.set);
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw ClaraApiException(
          '无法读取素材',
          response.statusCode,
          null,
          uri: target,
        );
      }
      return response;
    }

    final metadata = await read(uri, 'HEAD');
    final mimeType = metadata.headers.contentType?.mimeType ?? '';
    await metadata.drain<void>();
    if (mimeType.startsWith('video/')) {
      final poster = await _fetchVideoPoster(
        client,
        api,
        uri,
      ).timeout(const Duration(seconds: 8), onTimeout: () => null);
      return CapsuleMediaPreview(isVideo: true, thumbnail: poster);
    }
    if (!mimeType.startsWith('image/')) {
      return const CapsuleMediaPreview(isSupported: false);
    }
    try {
      final thumbnailUri = uri.replace(
        pathSegments: [...uri.pathSegments, 'thumbnail'],
      );
      Uint8List? bytes;
      try {
        final response = await read(thumbnailUri, 'GET');
        final isGeneratedThumbnail =
            response.headers.value('x-clara-thumbnail') == '1';
        final limit = isGeneratedThumbnail ? _posterLimit : _sourceLimit;
        final responseMimeType =
            response.headers.contentType?.mimeType ?? '';
        if ((isGeneratedThumbnail && responseMimeType != 'image/jpeg') ||
            (!isGeneratedThumbnail && responseMimeType != mimeType)) {
          await response.drain<void>();
          return const CapsuleMediaPreview();
        }
        bytes = await _readBounded(response, limit);
      } on Exception {
        final response = await read(uri, 'GET');
        if (response.headers.contentType?.mimeType != mimeType) {
          await response.drain<void>();
          return const CapsuleMediaPreview();
        }
        bytes = await _readBounded(response, _sourceLimit);
      }
      if (bytes == null) {
        return const CapsuleMediaPreview();
      }
      return CapsuleMediaPreview(
        thumbnail: await _thumbnail(bytes),
      );
    } on Exception {
      return const CapsuleMediaPreview();
    }
  }

  Future<Uint8List?> _readBounded(
    HttpClientResponse response,
    int maxBytes,
  ) async {
    if (response.contentLength > maxBytes) {
      await response.drain<void>();
      return null;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > maxBytes) {
        return null;
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<Uint8List?> _fetchVideoPoster(
    HttpClient client,
    ClaraApi api,
    Uri media,
  ) async {
    try {
      final uri = media.replace(
        pathSegments: [...media.pathSegments, 'poster'],
      );
      Future<HttpClientResponse> fetch() async {
        final request = await client.getUrl(uri);
        request.followRedirects = false;
        api.mediaHeaders.forEach(request.headers.set);
        return request.close();
      }

      var response = await fetch();
      if (response.statusCode == HttpStatus.serviceUnavailable) {
        await response.drain<void>();
        await Future<void>.delayed(const Duration(milliseconds: 950));
        response = await fetch();
      }
      if (response.statusCode != HttpStatus.ok ||
          response.headers.contentType?.mimeType != 'image/jpeg' ||
          response.contentLength > _posterLimit) {
        return null;
      }
      final poster = BytesBuilder(copy: false);
      await for (final bytes in response) {
        if (poster.length + bytes.length > _posterLimit) return null;
        poster.add(bytes);
      }
      final data = poster.takeBytes();
      return data.length > 2 && data[0] == 0xff && data[1] == 0xd8
          ? data
          : null;
    } on IOException {
      return null;
    }
  }

  Future<Uint8List?> _thumbnail(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final longest = math.max(descriptor.width, descriptor.height);
        final scale = math.min(1, _previewEdge / longest);
        final codec = await descriptor.instantiateCodec(
          targetWidth: math.max(1, (descriptor.width * scale).round()),
          targetHeight: math.max(1, (descriptor.height * scale).round()),
        );
        try {
          final frame = await codec.getNextFrame();
          try {
            final encoded = await frame.image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            return encoded == null ? null : Uint8List.sublistView(encoded);
          } finally {
            frame.image.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }
}
