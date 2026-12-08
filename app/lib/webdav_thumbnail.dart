import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/material.dart';

/// Restricts generated thumbnail requests to nearby tiles built by the grid.
class WebDavThumbnailQueue {
  static const maxSourceSize = 16 * 1024 * 1024;

  final _waiting = Queue<Future<void> Function()>();
  int _active = 0;

  Future<Uint8List?> fetch(
    Future<Uint8List?> Function() load,
    bool Function() tileExists,
  ) {
    final result = Completer<Uint8List?>();
    _waiting.add(() async {
      try {
        result.complete(tileExists() ? await load() : null);
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    _start();
    return result.future;
  }

  void _start() {
    while (_active < 2 && _waiting.isNotEmpty) {
      _active++;
      unawaited(
        _waiting.removeFirst()().whenComplete(() {
          _active--;
          _start();
        }),
      );
    }
  }
}

class WebDavGeneratedThumbnail extends StatefulWidget {
  const WebDavGeneratedThumbnail({
    super.key,
    required this.queue,
    required this.load,
    required this.placeholder,
    required this.fit,
  });

  final WebDavThumbnailQueue queue;
  final Future<Uint8List?> Function() load;
  final Widget placeholder;
  final BoxFit fit;

  @override
  State<WebDavGeneratedThumbnail> createState() =>
      _WebDavGeneratedThumbnailState();
}

class _WebDavGeneratedThumbnailState extends State<WebDavGeneratedThumbnail> {
  late final _image = widget.queue.fetch(widget.load, () => mounted);

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _image,
    builder: (_, snapshot) {
      final bytes = snapshot.data;
      if (bytes == null) return widget.placeholder;
      return Image.memory(
        bytes,
        fit: widget.fit,
        errorBuilder: (_, _, _) => widget.placeholder,
      );
    },
  );
}
