import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'api.dart';

/// Keeps versioned avatars in the app's temporary cache so returning to a
/// comment thread does not download the same image again. The URL includes the
/// avatar version, so changing a profile naturally creates a fresh cache entry.
class CachedAvatarImage extends StatefulWidget {
  const CachedAvatarImage({
    required this.api,
    required this.url,
    required this.size,
    this.cacheWidth,
    this.fit = BoxFit.cover,
    this.errorBuilder,
    super.key,
  });

  final ClaraApi api;
  final String url;
  final double size;
  final int? cacheWidth;
  final BoxFit fit;
  final Widget Function(BuildContext, Object, StackTrace?)? errorBuilder;

  @override
  State<CachedAvatarImage> createState() => _CachedAvatarImageState();
}

class _CachedAvatarImageState extends State<CachedAvatarImage> {
  static final Map<String, Future<File?>> _pending = {};
  late Future<File?> _image = _load(widget.api, widget.url);

  @override
  void didUpdateWidget(covariant CachedAvatarImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.api.baseUrl != widget.api.baseUrl) {
      _image = _load(widget.api, widget.url);
    }
  }

  static Future<File?> _load(ClaraApi api, String url) {
    final uri = Uri.parse(url);
    final userId =
        uri.queryParameters['user'] ??
        (uri.pathSegments.isEmpty ? '' : uri.pathSegments.last);
    final version = uri.queryParameters['v'] ?? '';
    final key = base64Url.encode(
      utf8.encode('${api.baseUrl}\n$userId\n$version'),
    );
    final existing = _pending[key];
    if (existing != null) return existing;
    final future = () async {
      try {
        final directory = Directory(
          '${Directory.systemTemp.path}/clara-avatar-cache',
        );
        await directory.create(recursive: true);
        final file = File('${directory.path}/$key.img');
        if (await file.exists() && await file.length() > 0) return file;

        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 12);
        try {
          final request = await client.getUrl(Uri.parse(url));
          api.mediaHeaders.forEach(request.headers.set);
          final response = await request.close().timeout(
            const Duration(seconds: 15),
          );
          if (response.statusCode != HttpStatus.ok) return null;
          final bytes = await response
              .fold<List<int>>(<int>[], (buffer, chunk) {
                if (buffer.length + chunk.length > 5 * 1024 * 1024) {
                  throw const HttpException('头像文件过大');
                }
                return buffer..addAll(chunk);
              })
              .timeout(const Duration(seconds: 15));
          if (bytes.isEmpty) return null;
          final temporary = File('${file.path}.tmp');
          await temporary.writeAsBytes(bytes, flush: true);
          await temporary.rename(file.path);
          return file;
        } finally {
          client.close(force: true);
        }
      } catch (_) {
        return null;
      }
    }();
    _pending[key] = future;
    future.then((file) {
      if (file == null) _pending.remove(key);
    });
    return future;
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<File?>(
    future: _image,
    builder: (context, snapshot) {
      final file = snapshot.data;
      if (file == null) {
        if (snapshot.connectionState != ConnectionState.done) {
          return SizedBox.square(dimension: widget.size);
        }
        return widget.errorBuilder?.call(
              context,
              snapshot.error ?? const HttpException('头像加载失败'),
              snapshot.stackTrace,
            ) ??
            const Icon(Icons.person_outline);
      }
      return Image.file(
        file,
        width: widget.size,
        height: widget.size,
        cacheWidth: widget.cacheWidth,
        fit: widget.fit,
        errorBuilder: widget.errorBuilder,
      );
    },
  );
}
