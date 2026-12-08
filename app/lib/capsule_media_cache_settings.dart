import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'capsule_media_cache.dart';
import 'video_segment_cache.dart';

class CapsuleMediaCacheSettingsTile extends StatefulWidget {
  const CapsuleMediaCacheSettingsTile({super.key});

  @override
  State<CapsuleMediaCacheSettingsTile> createState() =>
      _CapsuleMediaCacheSettingsTileState();
}

class _CapsuleMediaCacheSettingsTileState
    extends State<CapsuleMediaCacheSettingsTile> {
  final _cache = CapsuleMediaCache.shared;
  final _videoCache = VideoSegmentCache.shared;
  final _photoCache = VideoSegmentCache.originalPhotos;
  static const _player = MethodChannel('clara/hls-player');
  bool get _hasOriginalVideoCache =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  late Future<int> _size = _sizeBytes();
  bool _busy = false;

  Future<int> _sizeBytes() async => (await Future.wait([
    _cache.sizeBytes(),
    _videoCache.sizeBytes(),
    _photoCache.sizeBytes(),
    if (_hasOriginalVideoCache)
      _player.invokeMethod<int>('originalCacheSize').then((size) => size ?? 0),
  ])).fold<int>(0, (total, bytes) => total + bytes);

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
  }

  Future<void> _clear() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('清理素材缓存'),
          content: const Text('清理本机的照片、视频预览和原片缓存。下次查看时会重新加载。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('清理'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      await Future.wait([
        _cache.clear(),
        _videoCache.clear(),
        _photoCache.clear(),
        if (_hasOriginalVideoCache)
          _player.invokeMethod<void>('clearOriginalCache'),
      ]);
      if (!mounted) return;
      setState(() => _size = _sizeBytes());
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已清理素材缓存')));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('素材缓存清理失败，请重试。')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<int>(
    future: _size,
    builder: (context, snapshot) => ListTile(
      leading: const Icon(Icons.cleaning_services_outlined),
      title: const Text('清理素材缓存'),
      subtitle: Text(
        snapshot.hasData
            ? '预览和原始素材 · ${_formatSize(snapshot.data!)}'
            : '预览和原始素材',
      ),
      trailing: const Icon(Icons.chevron_right),
      enabled: !_busy && snapshot.data != 0,
      onTap: _clear,
    ),
  );
}
