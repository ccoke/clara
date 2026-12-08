import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'media_gallery.dart';

/// A visual asset returned by Android's MediaStore bridge.
class LocalGalleryAsset extends GalleryAsset {
  const LocalGalleryAsset({
    required super.id,
    required super.name,
    required super.kind,
    super.durationMs,
    this.album = '',
  });

  final String album;

  factory LocalGalleryAsset.fromMap(Map<dynamic, dynamic> map) =>
      LocalGalleryAsset(
        id: '${map['id'] ?? ''}',
        name: '${map['name'] ?? '素材'}',
        kind: '${map['kind'] ?? 'image'}',
        durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
        album: '${map['album'] ?? ''}',
      );
}

class LocalGalleryExport {
  const LocalGalleryExport({required this.path, required this.name});

  final String path;
  final String name;

  factory LocalGalleryExport.fromMap(Map<dynamic, dynamic> map) =>
      LocalGalleryExport(
        path: '${map['path'] ?? ''}',
        name: '${map['name'] ?? '素材'}',
      );
}

const _galleryChannel = MethodChannel('clara/local_gallery');

Future<String> localGalleryAccess({bool request = false}) async {
  final result = await _galleryChannel.invokeMethod<String>(
    request ? 'requestAccess' : 'access',
  );
  return result ?? 'denied';
}

Future<List<LocalGalleryAsset>> listLocalGalleryAssets({
  String kind = 'all',
  int offset = 0,
  int limit = 120,
}) async {
  final raw = await _galleryChannel.invokeMethod<List<dynamic>>('list', {
    'kind': kind,
    'offset': offset,
    'limit': limit,
  });
  return (raw ?? const <dynamic>[])
      .whereType<Map>()
      .map(LocalGalleryAsset.fromMap)
      .where((item) => item.id.isNotEmpty)
      .toList(growable: false);
}

Future<Uint8List?> localGalleryThumbnail(String id, {int size = 360}) async {
  final data = await _galleryChannel.invokeMethod<Uint8List>('thumbnail', {
    'id': id,
    'size': size,
  });
  return data;
}

Future<LocalGalleryExport> exportLocalGalleryAsset(
  LocalGalleryAsset asset,
) async {
  final raw = await _galleryChannel.invokeMethod<Map<dynamic, dynamic>>(
    'export',
    {'id': asset.id},
  );
  if (raw == null) throw StateError('系统没有返回素材文件');
  return LocalGalleryExport.fromMap(raw);
}

Future<List<LocalGalleryAsset>?> pickSystemGallery({
  bool imagesOnly = false,
}) async {
  final result = await _galleryChannel.invokeListMethod<Map>('pickSystem', {
    'imagesOnly': imagesOnly,
  });
  return result?.map(LocalGalleryAsset.fromMap).toList();
}

typedef LocalGalleryResult = ({
  List<LocalGalleryAsset> assets,
  bool useSystemPicker,
});

enum _AccessChoice { request, systemPicker }

Future<LocalGalleryResult?> showLocalGallery(
  BuildContext context, {
  bool imagesOnly = false,
}) async {
  var access = await localGalleryAccess();
  if (access == 'denied') {
    if (!context.mounted) return null;
    final choice = await showDialog<_AccessChoice>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('访问照片和视频'),
        content: const Text('允许 Clara 浏览相册，或者通过系统选择器只分享选中的素材。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, _AccessChoice.systemPicker),
            child: const Text('使用系统选择器'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, _AccessChoice.request),
            child: const Text('授权相册'),
          ),
        ],
      ),
    );
    if (choice == null || !context.mounted) return null;
    if (choice == _AccessChoice.request) {
      access = await localGalleryAccess(request: true);
    }
    if (access == 'denied') {
      return (assets: <LocalGalleryAsset>[], useSystemPicker: true);
    }
  }
  if (!context.mounted) return null;
  final result = await Navigator.of(context).push<List<LocalGalleryAsset>>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _LocalGalleryPage(access: access, imagesOnly: imagesOnly),
    ),
  );
  return result == null ? null : (assets: result, useSystemPicker: false);
}

class _LocalGalleryPage extends StatefulWidget {
  const _LocalGalleryPage({required this.access, required this.imagesOnly});

  final bool imagesOnly;

  final String access;

  @override
  State<_LocalGalleryPage> createState() => _LocalGalleryPageState();
}

class _LocalGalleryPageState extends State<_LocalGalleryPage> {
  static const _pageSize = 72;

  final _scroll = ScrollController();
  final _selected = <String, LocalGalleryAsset>{};
  final _assets = <LocalGalleryAsset>[];
  late String _access = widget.access;
  late String _kind = widget.imagesOnly ? 'image' : 'all';
  int _request = 0;
  bool _loading = false;
  bool _hasMore = true;
  bool _failed = false;
  bool _requestingAccess = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_loadNearEnd);
    unawaited(_load(reset: true));
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _loadNearEnd() {
    if (_scroll.position.extentAfter < 420 && !_failed) {
      unawaited(_load());
    }
  }

  Future<void> _load({bool reset = false}) async {
    if (!reset && (_loading || !_hasMore)) return;
    final request = ++_request;
    setState(() {
      if (reset) {
        _assets.clear();
        _hasMore = true;
      }
      _loading = true;
      _failed = false;
    });
    try {
      final page = await listLocalGalleryAssets(
        kind: _kind,
        offset: _assets.length,
        limit: _pageSize,
      );
      if (!mounted || request != _request) return;
      setState(() {
        _assets.addAll(page);
        _hasMore = page.length == _pageSize;
      });
    } catch (_) {
      if (mounted && request == _request) setState(() => _failed = true);
    } finally {
      if (mounted && request == _request) {
        setState(() => _loading = false);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _scroll.hasClients) _loadNearEnd();
        });
      }
    }
  }

  Future<void> _reselect() async {
    if (_requestingAccess) return;
    setState(() => _requestingAccess = true);
    try {
      final access = await localGalleryAccess(request: true);
      if (!mounted) return;
      setState(() => _access = access);
      await _load(reset: true);
    } on PlatformException {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('暂时无法更新相册授权')));
      }
    } finally {
      if (mounted) setState(() => _requestingAccess = false);
    }
  }

  void _changeTab(int index) {
    final kind = ['all', 'image', 'video'][index];
    if (_kind == kind) return;
    _kind = kind;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    unawaited(_load(reset: true));
  }

  void _toggle(LocalGalleryAsset asset) {
    setState(() {
      if (_selected.remove(asset.id) == null) _selected[asset.id] = asset;
    });
  }

  Future<void> _preview(List<LocalGalleryAsset> assets, int initial) =>
      showGalleryPreview(
        context,
        assets: assets,
        initial: initial,
        selected: () => _selected.keys.toList(growable: false),
        onToggle: _toggle,
        buildMedia: (_, asset, active) => asset.isVideo && active
            ? GalleryVideoPreview(
                key: ValueKey(asset.id),
                createController: () =>
                    VideoPlayerController.contentUri(Uri.parse(asset.id)),
              )
            : _LocalThumbnail(
                key: ValueKey(asset.id),
                asset: asset,
                large: true,
              ),
      );

  @override
  Widget build(BuildContext context) {
    final order = {
      for (final (index, id) in _selected.keys.indexed) id: index + 1,
    };
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            tooltip: '关闭',
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close),
          ),
          title: Text(widget.imagesOnly ? '选择照片' : '选择素材'),
          bottom: widget.imagesOnly
              ? null
              : TabBar(
                  onTap: _changeTab,
                  tabs: const [
                    Tab(text: '全部'),
                    Tab(text: '照片'),
                    Tab(text: '视频'),
                  ],
                ),
        ),
        body: Column(
          children: [
            if (_access != 'full')
              ListTile(
                dense: true,
                title: Text(_access == 'limited' ? '仅显示已授权的素材' : '尚未获得相册权限'),
                trailing: TextButton(
                  onPressed: _requestingAccess ? null : _reselect,
                  child: const Text('管理授权'),
                ),
              ),
            Expanded(child: _buildGrid(order)),
          ],
        ),
        bottomNavigationBar: GallerySelectionBar(
          count: _selected.length,
          action: '完成',
          onPreview: () => _preview(_selected.values.toList(), 0),
          onConfirm: () => Navigator.pop(context, _selected.values.toList()),
        ),
      ),
    );
  }

  Widget _buildGrid(Map<String, int> order) {
    Widget retry() => TextButton(
      onPressed: () => _load(reset: _assets.isEmpty),
      child: Text(_assets.isEmpty ? '加载相册失败，重试' : '重试'),
    );
    if (_assets.isEmpty) {
      return Center(
        child: _failed
            ? retry()
            : _loading
            ? const CircularProgressIndicator()
            : const Text('没有可选素材'),
      );
    }
    return GalleryMediaGrid<LocalGalleryAsset>(
      controller: _scroll,
      assets: _assets,
      order: order,
      buildThumbnail: (_, asset) => _LocalThumbnail(asset: asset),
      onPreview: (index) => _preview(_assets, index),
      onToggle: _toggle,
      trailing: _failed
          ? retry()
          : _loading
          ? const CircularProgressIndicator()
          : null,
    );
  }
}

class _LocalThumbnail extends StatefulWidget {
  const _LocalThumbnail({required this.asset, this.large = false, super.key});

  final LocalGalleryAsset asset;
  final bool large;

  @override
  State<_LocalThumbnail> createState() => _LocalThumbnailState();
}

class _LocalThumbnailState extends State<_LocalThumbnail> {
  late final _pixels = localGalleryThumbnail(
    widget.asset.id,
    size: widget.large ? 1200 : 256,
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _pixels,
    builder: (context, snapshot) {
      final bytes = snapshot.data;
      if (bytes != null) {
        return Image.memory(
          bytes,
          fit: widget.large ? BoxFit.contain : BoxFit.cover,
          errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
        );
      }
      return ColoredBox(
        color: widget.large
            ? Colors.black
            : Theme.of(context).colorScheme.surfaceContainerHighest,
        child: Center(
          child: Icon(
            widget.asset.isVideo
                ? Icons.videocam_outlined
                : Icons.image_outlined,
            color: widget.large ? Colors.white70 : null,
          ),
        ),
      );
    },
  );
}
