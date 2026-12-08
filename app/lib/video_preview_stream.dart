import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'video_segment_cache.dart';

/// Gives the Android player the same direct connection to Clara as Dart.
class VideoPreviewStream {
  VideoPreviewStream(
    this._original,
    this._headers, {
    this.cacheScope,
    VideoSegmentCache? cache,
  }) : _cache = cache ?? VideoSegmentCache.shared;

  final Uri _original;
  final Map<String, String> _headers;
  final String? cacheScope;
  final VideoSegmentCache _cache;
  final _key = List.generate(
    24,
    (_) => _random.nextInt(256),
  ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  static final _random = Random.secure();

  final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..autoUncompress = false
    ..findProxy = ((_) => 'DIRECT');
  HttpServer? _server;
  Uri? _playlist;
  String? _playlistPrefix;
  bool _useHeaderAuthentication = false;
  String? _cacheNamespace;
  DateTime? _expires;
  bool _masterAuthorized = false;
  bool _closed = false;

  Future<int> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      throw StateError('视频预览已关闭');
    }
    _server = server;
    server.listen((request) => unawaited(_forward(request)));
    return server.port;
  }

  Uri get original => _local(_original.replace(queryParameters: {'key': _key}));

  Uri preview(Uri playlist, {String? mediaVersion, int? expiresAt}) {
    if (playlist.origin != _original.origin ||
        playlist.path != '${_original.path}/hls/master.m3u8' ||
        playlist.queryParameters['token']?.isNotEmpty != true) {
      throw const FormatException('无效的视频预览地址');
    }
    _playlist = playlist;
    _playlistPrefix = '${_original.path}/hls/';
    _useHeaderAuthentication = false;
    _masterAuthorized = false;
    _expires = expiresAt == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(expiresAt * 1000, isUtc: true);
    _cacheNamespace =
        cacheScope != null && mediaVersion != null && mediaVersion.isNotEmpty
        ? jsonEncode([
            cacheScope,
            _original.origin,
            _original.path,
            mediaVersion,
          ])
        : null;
    return _local(playlist.replace(queryParameters: {'token': _key}));
  }

  Uri authenticatedWebDavPreview(Uri playlist, {required String version}) {
    final segments = [..._original.pathSegments];
    final section = segments.length - 2;
    if (section < 0 ||
        segments[section] != 'webdav-original' ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(version) ||
        playlist.origin != _original.origin ||
        playlist.hasQuery ||
        playlist.hasFragment) {
      throw const FormatException('无效的 WebDAV HLS 地址');
    }
    segments[section] = 'webdav-hls';
    segments.addAll(['assets', version, 'master.m3u8']);
    final expected = Uri(pathSegments: ['', ...segments]).path;
    if (playlist.path != expected) {
      throw const FormatException('无效的 WebDAV HLS 地址');
    }
    _playlist = playlist;
    _playlistPrefix = playlist.path.substring(
      0,
      playlist.path.lastIndexOf('/') + 1,
    );
    _useHeaderAuthentication = true;
    _masterAuthorized = false;
    _expires = DateTime.now().add(const Duration(minutes: 5));
    _cacheNamespace = cacheScope == null
        ? null
        : jsonEncode([cacheScope, playlist.origin, playlist.path]);
    return _local(playlist.replace(queryParameters: {'token': _key}));
  }

  String _authenticatedManifest(String manifest, Uri playlist) {
    String cacheUrl(String raw) {
      final asset = playlist.resolve(raw);
      if (asset.origin != playlist.origin ||
          !asset.path.startsWith(_playlistPrefix!) ||
          asset.hasQuery ||
          asset.hasFragment ||
          !_hasSafeSegments(asset)) {
        throw const FormatException('无效的 WebDAV HLS 分片地址');
      }
      return Uri(
        pathSegments: ['', ...asset.pathSegments],
        queryParameters: {'token': _key},
      ).toString();
    }

    return manifest
        .split('\n')
        .map((line) {
          final value = line.trim();
          if (value.isEmpty) return line;
          if (!value.startsWith('#')) return cacheUrl(value);
          return line.replaceAllMapped(
            RegExp(r'URI="([^"]+)"'),
            (match) => 'URI="${cacheUrl(match[1]!)}"',
          );
        })
        .join('\n');
  }

  bool _hasSafeSegments(Uri uri) => !uri.pathSegments.any(
    (part) => part == '..' || part.contains('/') || part.contains('\\'),
  );

  Uri _local(Uri upstream) => upstream.replace(
    scheme: 'http',
    host: InternetAddress.loopbackIPv4.address,
    port: _server!.port,
  );

  Future<void> _forward(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        return;
      }
      final path = request.uri.path;
      final isOriginal =
          path == _original.path && request.uri.queryParameters['key'] == _key;
      final playlist = _playlist;
      final isPreview =
          playlist != null &&
          request.uri.queryParameters['token'] == _key &&
          path.startsWith(_playlistPrefix!) &&
          _hasSafeSegments(request.uri);
      if (!isOriginal && !isPreview) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final target = isOriginal ? _original : playlist!.replace(path: path);
      if (isPreview && path == playlist.path) _masterAuthorized = false;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final generation = _cache.generation;
      final namespace =
          isPreview &&
              _masterAuthorized &&
              _expires?.isAfter(DateTime.now()) == true &&
              VideoSegmentCache.eligible(path)
          ? _cacheNamespace
          : null;
      if (namespace != null) {
        final bytes = await _cache.read(namespace, path, generation);
        if (bytes != null &&
            _expires?.isAfter(DateTime.now()) == true &&
            generation == _cache.generation &&
            _serveCached(request, bytes, range)) {
          return;
        }
      }
      final upstream = await _client.openUrl(request.method, target);
      upstream.followRedirects = false;
      if (isOriginal || _useHeaderAuthentication) {
        _headers.forEach(upstream.headers.set);
      }
      upstream.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (range != null) upstream.headers.set(HttpHeaders.rangeHeader, range);

      final source = await upstream.close().timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          upstream.abort();
          throw TimeoutException('读取视频响应超时');
        },
      );
      response.statusCode = source.statusCode;
      if (isPreview &&
          (source.statusCode == HttpStatus.notFound ||
              source.statusCode == HttpStatus.forbidden ||
              source.statusCode == HttpStatus.unauthorized)) {
        _masterAuthorized = false;
      }
      for (final name in [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
      ]) {
        final value = source.headers.value(name);
        if (value != null) response.headers.set(name, value);
      }
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (isPreview &&
          request.method == 'GET' &&
          source.statusCode == HttpStatus.ok &&
          path.endsWith('.m3u8')) {
        final manifest = await utf8.decoder
            .bind(source.timeout(const Duration(seconds: 15)))
            .join();
        if (!manifest.startsWith('#EXTM3U')) {
          response.statusCode = HttpStatus.badGateway;
          return;
        }
        final local = utf8.encode(
          _useHeaderAuthentication
              ? _authenticatedManifest(manifest, target)
              : manifest.replaceAll(
                  'token=${target.queryParameters['token']}',
                  'token=$_key',
                ),
        );
        response.contentLength = local.length;
        if (path == playlist.path) _masterAuthorized = true;
        response.add(local);
        return;
      }
      if (source.contentLength >= 0) {
        response.contentLength = source.contentLength;
      }
      final body = source.timeout(const Duration(seconds: 15));
      if (namespace != null &&
          request.method == 'GET' &&
          _fullSegment(source)) {
        final copy = BytesBuilder(copy: false);
        await response.addStream(
          body.map<List<int>>((bytes) {
            copy.add(bytes);
            return bytes;
          }),
        );
        if (copy.length == source.contentLength) {
          await _cache.write(namespace, path, copy.takeBytes(), generation);
        }
      } else {
        await response.addStream(body);
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badGateway;
      } on StateError {
        // Closing the response ends a stream that has already started.
      }
    } finally {
      try {
        await response.close();
      } catch (_) {
        // The player may close the connection when seeking or leaving.
      }
    }
  }

  bool _fullSegment(HttpClientResponse response) {
    final size = response.contentLength;
    if (size < 1 || size > VideoSegmentCache.maxSegmentBytes) return false;
    return response.statusCode == HttpStatus.ok ||
        (response.statusCode == HttpStatus.partialContent &&
            response.headers.value(HttpHeaders.contentRangeHeader) ==
                'bytes 0-${size - 1}/$size');
  }

  bool _serveCached(HttpRequest request, Uint8List bytes, String? range) {
    var start = 0;
    var end = bytes.length - 1;
    final response = request.response;
    if (range != null) {
      final parts = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range);
      if (parts == null) return false;
      final first = int.tryParse(parts[1]!);
      final last = int.tryParse(parts[2]!);
      if ((first == null && last == null) ||
          (parts[1]!.isNotEmpty && first == null) ||
          (parts[2]!.isNotEmpty && last == null)) {
        return false;
      }
      if (first == null) {
        start = max(0, bytes.length - last!);
      } else {
        start = first;
        end = min(end, last ?? end);
      }
      if (start > end) return false;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
    }
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.headers.contentType = request.uri.path.endsWith('.m4s')
        ? ContentType('video', 'iso.segment')
        : ContentType('video', 'mp4');
    response.contentLength = end - start + 1;
    if (request.method == 'GET') {
      response.add(Uint8List.sublistView(bytes, start, end + 1));
    }
    return true;
  }

  void close() {
    _closed = true;
    _client.close(force: true);
    final server = _server;
    if (server != null) unawaited(server.close(force: true));
  }
}
