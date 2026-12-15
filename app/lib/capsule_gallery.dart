import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'android_hls_player.dart';
import 'api.dart';
import 'capsule_media_cache.dart';
import 'capsule_video_layout.dart';
import 'video_preview_stream.dart';
import 'video_segment_cache.dart';

Future<CapsuleMediaPreview> _loadGalleryPreview(
  ClaraApi api,
  String mediaId,
  String? cacheScope,
) async {
  if (cacheScope != null) {
    return CapsuleMediaCache.shared.load(
      scope: cacheScope,
      api: api,
      mediaId: mediaId,
    );
  }
  final type = await api
      .mediaContentType(mediaId)
      .timeout(const Duration(seconds: 12));
  final isVideo = type.startsWith('video/');
  return CapsuleMediaPreview(
    isVideo: isVideo,
    isSupported: isVideo || type.startsWith('image/'),
  );
}

/// Reusable capsule media layout. The same viewer is used by the compact
/// timeline card and the detail page so swiping always follows media order.
class CapsuleGallery extends StatelessWidget {
  const CapsuleGallery({
    required this.api,
    required this.mediaIds,
    this.grid = false,
    this.cacheScope,
    this.sharedMediaIds = const {},
    this.selectedMediaIds = const {},
    this.onMediaSelection,
    super.key,
  });

  final ClaraApi api;
  final List<String> mediaIds;
  final bool grid;
  final String? cacheScope;
  final Set<String> sharedMediaIds;
  final Set<String> selectedMediaIds;
  final void Function(String, bool)? onMediaSelection;

  @override
  Widget build(BuildContext context) {
    if (mediaIds.isEmpty) return const SizedBox.shrink();
    Widget tile(int index) {
      final id = mediaIds[index];
      final selected = selectedMediaIds.contains(id);
      return Stack(
        key: ValueKey(id),
        fit: StackFit.expand,
        children: [
          _GalleryTile(
            api: api,
            mediaId: id,
            index: index,
            mediaIds: mediaIds,
            cacheScope: cacheScope,
          ),
          if (sharedMediaIds.contains(id))
            const Positioned(
              left: 5,
              bottom: 5,
              child: Tooltip(
                message: '正在分享',
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.all(Radius.circular(6)),
                  ),
                  child: Padding(
                    padding: EdgeInsets.all(4),
                    child: Icon(Icons.link, size: 16, color: Colors.white),
                  ),
                ),
              ),
            ),
          if (onMediaSelection case final toggle?)
            Positioned(
              top: 0,
              right: 0,
              child: IconButton(
                tooltip: selected ? '取消选择素材 ${index + 1}' : '选择素材 ${index + 1}',
                isSelected: selected,
                icon: const Icon(Icons.radio_button_unchecked),
                selectedIcon: const Icon(Icons.check_circle),
                style: IconButton.styleFrom(
                  backgroundColor: selected
                      ? Theme.of(context).colorScheme.primary
                      : Colors.black54,
                  foregroundColor: selected
                      ? Theme.of(context).colorScheme.onPrimary
                      : Colors.white,
                ),
                onPressed: () => toggle(id, !selected),
              ),
            ),
        ],
      );
    }

    if (grid) {
      return GridView.count(
        crossAxisCount: 3,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        children: List.generate(mediaIds.length, tile),
      );
    }
    return SizedBox(
      height: 92,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: mediaIds.length,
        separatorBuilder: (_, index) => const SizedBox(width: 8),
        itemBuilder: (_, index) => SizedBox(width: 92, child: tile(index)),
      ),
    );
  }
}

class _GalleryTile extends StatefulWidget {
  const _GalleryTile({
    required this.api,
    required this.mediaId,
    required this.index,
    required this.mediaIds,
    required this.cacheScope,
  });

  final ClaraApi api;
  final String mediaId;
  final int index;
  final List<String> mediaIds;
  final String? cacheScope;

  @override
  State<_GalleryTile> createState() => _GalleryTileState();
}

class _GalleryTileState extends State<_GalleryTile> {
  late Future<CapsuleMediaPreview> _preview = _loadPreview();

  Future<CapsuleMediaPreview> _loadPreview() =>
      _loadGalleryPreview(widget.api, widget.mediaId, widget.cacheScope);

  @override
  void didUpdateWidget(covariant _GalleryTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cacheScope != widget.cacheScope ||
        oldWidget.api != widget.api ||
        oldWidget.mediaId != widget.mediaId) {
      _preview = _loadPreview();
    }
  }

  @override
  Widget build(BuildContext context) => Material(
    borderRadius: BorderRadius.circular(12),
    clipBehavior: Clip.antiAlias,
    color: Theme.of(context).colorScheme.surfaceContainerHighest,
    child: FutureBuilder<CapsuleMediaPreview>(
      key: ValueKey(_preview),
      future: _preview,
      builder: (context, snapshot) {
        return InkWell(
          onTap: snapshot.hasError
              ? () => setState(() => _preview = _loadPreview())
              : snapshot.hasData
              ? () => _open(snapshot.data!)
              : () {},
          child: snapshot.hasError
              ? const Tooltip(message: '重试加载素材', child: Icon(Icons.refresh))
              : !snapshot.hasData
              ? const Center(
                  child: SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : snapshot.data!.isVideo
              ? _videoPoster(snapshot.data!.thumbnail)
              : _photo(snapshot.data!.thumbnail),
        );
      },
    ),
  );

  Widget _videoPoster(Uint8List? thumbnail) {
    const play = Icon(Icons.play_circle_outline, size: 34);
    return Tooltip(
      message: '播放视频',
      child: thumbnail == null
          ? play
          : Stack(
              fit: StackFit.expand,
              children: [
                Image.memory(
                  thumbnail,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
                const Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black45,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.play_circle_outline,
                      size: 34,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _photo(Uint8List? thumbnail) => thumbnail == null
      ? Image.network(
          '${widget.api.baseUrl}/media/${Uri.encodeComponent(widget.mediaId)}',
          headers: widget.api.mediaHeaders,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
        )
      : Image.memory(
          thumbnail,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
        );

  Future<void> _open(CapsuleMediaPreview preview) async {
    await showDialog<void>(
      context: context,
      builder: (_) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: _GalleryViewer(
          api: widget.api,
          mediaIds: List.of(widget.mediaIds),
          initialIndex: widget.index,
          initialPreview: preview,
          cacheScope: widget.cacheScope,
        ),
      ),
    );
  }
}

class _GalleryViewer extends StatefulWidget {
  const _GalleryViewer({
    required this.api,
    required this.mediaIds,
    required this.initialIndex,
    required this.initialPreview,
    required this.cacheScope,
  });

  final ClaraApi api;
  final List<String> mediaIds;
  final int initialIndex;
  final CapsuleMediaPreview initialPreview;
  final String? cacheScope;

  @override
  State<_GalleryViewer> createState() => _GalleryViewerState();
}

class _GalleryViewerState extends State<_GalleryViewer> {
  late final PageController _pages = PageController(
    initialPage: widget.initialIndex,
  );
  late int _index = widget.initialIndex;
  int? _savingIndex;
  double? _saveProgress;

  Future<void> _saveOriginal() async {
    if (_savingIndex != null) return;
    final index = _index;
    final messenger = ScaffoldMessenger.of(context);
    setState(() {
      _savingIndex = index;
      _saveProgress = null;
    });
    var message = '原素材已保存到相册';
    try {
      await widget.api.saveOriginalMediaToAlbum(
        widget.mediaIds[index],
        onProgress: (value) {
          if (mounted) setState(() => _saveProgress = value);
        },
      );
    } on PlatformException catch (error) {
      message = error.message ?? '无法写入手机相册，请重试。';
    } on HttpException catch (error) {
      message = error.message;
    } catch (_) {
      message = '保存原素材失败，请检查网络和手机存储空间后重试。';
    } finally {
      if (mounted) setState(() => _savingIndex = null);
    }
    if (messenger.mounted) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    appBar: AppBar(
      backgroundColor: Colors.black,
      foregroundColor: Colors.white,
      title: Text('${_index + 1} / ${widget.mediaIds.length}'),
      actions: [
        if (defaultTargetPlatform == TargetPlatform.android)
          IconButton(
            tooltip: '保存原素材到相册',
            onPressed: _savingIndex == null ? _saveOriginal : null,
            icon: const Icon(Icons.download_outlined),
          ),

        IconButton(
          tooltip: '关闭素材预览',
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.close),
        ),
      ],
      bottom: _savingIndex == null
          ? null
          : PreferredSize(
              preferredSize: const Size.fromHeight(36),
              child: _PhotoProgress(
                label: _saveProgress == 1
                    ? '正在写入相册'
                    : '下载第 ${_savingIndex! + 1} 项原素材',
                value: _saveProgress == 1 ? null : _saveProgress,
              ),
            ),
    ),
    body: PageView.builder(
      controller: _pages,
      itemCount: widget.mediaIds.length,
      onPageChanged: (index) => setState(() => _index = index),
      itemBuilder: (_, index) => _GalleryViewerPage(
        key: ValueKey(widget.mediaIds[index]),
        api: widget.api,
        mediaId: widget.mediaIds[index],
        active: index == _index,
        initialPreview: index == widget.initialIndex
            ? widget.initialPreview
            : null,
        cacheScope: widget.cacheScope,
      ),
    ),
  );
}

class _GalleryViewerPage extends StatefulWidget {
  const _GalleryViewerPage({
    super.key,
    required this.api,
    required this.mediaId,
    required this.active,
    required this.initialPreview,
    required this.cacheScope,
  });

  final ClaraApi api;
  final String mediaId;
  final bool active;
  final CapsuleMediaPreview? initialPreview;
  final String? cacheScope;

  @override
  State<_GalleryViewerPage> createState() => _GalleryViewerPageState();
}

class _GalleryViewerPageState extends State<_GalleryViewerPage> {
  late Future<CapsuleMediaPreview> _preview = _loadPreview();
  int _photoAttempt = 0;
  HttpClient? _photoClient;
  Uint8List? _originalPhoto;
  ImageChunkEvent? _photoProgress;
  bool _photoFailed = false;
  bool _useNetworkImage = false;
  bool _photoStarted = false;
  VoidCallback? _storePhoto;

  @override
  void dispose() {
    _photoClient?.close(force: true);
    super.dispose();
  }

  void _retryPhoto() {
    setState(() {
      _photoAttempt++;
      _photoStarted = false;
      _photoFailed = false;
      _photoProgress = null;
      _originalPhoto = null;
      _storePhoto = null;
    });
  }

  Future<void> _loadOriginalPhoto() async {
    final cache = VideoSegmentCache.originalPhotos;
    final scope = widget.cacheScope;
    final uri = Uri.parse(
      '${widget.api.baseUrl}/media/${Uri.encodeComponent(widget.mediaId)}',
    );
    final generation = cache.generation;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    _photoClient = client;
    try {
      final key = uri.toString();
      final cached = scope == null
          ? null
          : await cache.read(scope, key, generation);
      if (!mounted) return;
      if (cached != null) {
        setState(() => _originalPhoto = cached);
        return;
      }
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      widget.api.mediaHeaders.forEach(request.headers.set);
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      if (response.statusCode != HttpStatus.ok ||
          response.headers.contentType?.primaryType != 'image') {
        throw const HttpException('无法读取原图');
      }
      if (response.contentLength > cache.maxEntryBytes) {
        if (mounted) setState(() => _useNetworkImage = true);
        return;
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 20))) {
        if (!mounted) return;
        if (bytes.length + chunk.length > cache.maxEntryBytes) {
          setState(() => _useNetworkImage = true);
          return;
        }
        bytes.add(chunk);
        setState(() {
          _photoProgress = ImageChunkEvent(
            cumulativeBytesLoaded: bytes.length,
            expectedTotalBytes: response.contentLength > 0
                ? response.contentLength
                : null,
          );
        });
      }
      final photo = bytes.takeBytes();
      if (photo.isEmpty) throw const HttpException('原图为空');
      if (!mounted) return;
      setState(() {
        _originalPhoto = photo;
        if (scope != null) {
          _storePhoto = () =>
              unawaited(cache.write(scope, key, photo, generation));
        }
      });
    } catch (_) {
      if (mounted) setState(() => _photoFailed = true);
    } finally {
      client.close(force: true);
      if (_photoClient == client) _photoClient = null;
    }
  }

  Future<CapsuleMediaPreview> _loadPreview() async =>
      widget.initialPreview ??
      await _loadGalleryPreview(widget.api, widget.mediaId, widget.cacheScope);

  @override
  Widget build(BuildContext context) => FutureBuilder<CapsuleMediaPreview>(
    future: _preview,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Center(
          child: TextButton.icon(
            onPressed: () => setState(() {
              _preview = _loadPreview();
            }),
            icon: const Icon(Icons.refresh, color: Colors.white),
            label: const Text('重试加载素材', style: TextStyle(color: Colors.white)),
          ),
        );
      }
      if (!snapshot.hasData) {
        return const Center(
          child: CircularProgressIndicator(color: Colors.white),
        );
      }
      final preview = snapshot.data!;
      if (!preview.isSupported) {
        return const Center(
          child: Text('暂时无法预览此素材', style: TextStyle(color: Colors.white)),
        );
      }
      if (preview.isVideo) {
        return widget.active
            ? _GalleryVideoPlayer(
                api: widget.api,
                mediaId: widget.mediaId,
                cacheScope: widget.cacheScope,
              )
            : const Center(
                child: Icon(Icons.play_circle_outline, color: Colors.white),
              );
      }
      return _photo(preview.thumbnail);
    },
  );

  Widget _photo(Uint8List? fallback) {
    Widget placeholder({bool failed = false, ImageChunkEvent? chunk}) => Stack(
      alignment: Alignment.center,
      fit: StackFit.expand,
      children: [
        if (fallback != null)
          Image.memory(
            fallback,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          ),
        Align(
          alignment: fallback == null
              ? Alignment.center
              : Alignment.bottomCenter,
          child: SafeArea(
            minimum: const EdgeInsets.all(16),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.black87,
                borderRadius: BorderRadius.circular(12),
              ),
              child: failed
                  ? TextButton.icon(
                      onPressed: _retryPhoto,
                      icon: const Icon(Icons.refresh, color: Colors.white),
                      label: const Text(
                        '原图加载失败，点击重试',
                        style: TextStyle(color: Colors.white),
                      ),
                    )
                  : _PhotoProgress(chunk: chunk),
            ),
          ),
        ),
      ],
    );

    if (!_useNetworkImage && widget.cacheScope != null) {
      if (widget.active && !_photoStarted) {
        _photoStarted = true;
        unawaited(_loadOriginalPhoto());
      }
      if (_originalPhoto case final photo?) {
        return Image.memory(
          photo,
          fit: BoxFit.contain,
          frameBuilder: (_, child, frame, _) {
            if (frame == null) return placeholder(chunk: _photoProgress);
            _storePhoto?.call();
            _storePhoto = null;
            return child;
          },
          errorBuilder: (_, _, _) => placeholder(failed: true),
        );
      }
      return placeholder(failed: _photoFailed, chunk: _photoProgress);
    }
    return Image.network(
      '${widget.api.baseUrl}/media/${Uri.encodeComponent(widget.mediaId)}',
      key: ValueKey(_photoAttempt),
      headers: widget.api.mediaHeaders,
      fit: BoxFit.contain,
      frameBuilder: (_, child, frame, _) =>
          frame == null ? placeholder() : child,
      loadingBuilder: (_, child, chunk) =>
          chunk == null ? child : placeholder(chunk: chunk),
      errorBuilder: (_, _, _) => placeholder(failed: true),
    );
  }
}

class CapsuleMediaContentPreview extends StatelessWidget {
  const CapsuleMediaContentPreview({
    super.key,
    required this.api,
    required this.mediaId,
    required this.cacheScope,
    this.active = true,
  });

  final ClaraApi api;
  final String mediaId;
  final String? cacheScope;
  final bool active;

  @override
  Widget build(BuildContext context) => _GalleryViewerPage(
    key: ValueKey(mediaId),
    api: api,
    mediaId: mediaId,
    active: active,
    initialPreview: null,
    cacheScope: cacheScope,
  );
}

class _PhotoProgress extends StatelessWidget {
  const _PhotoProgress({this.chunk, this.label = '加载原图', this.value});

  final ImageChunkEvent? chunk;
  final String label;
  final double? value;

  @override
  Widget build(BuildContext context) {
    final total = chunk?.expectedTotalBytes;
    final progress =
        value ??
        (total == null || total <= 0
            ? null
            : (chunk!.cumulativeBytesLoaded / total).clamp(0.0, 1.0));
    final percent = progress == null ? null : (progress * 100).floor();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(
              value: progress,
              color: Colors.white,
              backgroundColor: Colors.white24,
              strokeWidth: 2,
              semanticsLabel: '$label进度',
            ),
          ),
          Text(
            percent == null ? '$label…' : '$label $percent%',
            style: const TextStyle(color: Colors.white, fontSize: 12),
          ),
        ],
      ),
    );
  }
}

class _GalleryVideoPlayer extends StatefulWidget {
  const _GalleryVideoPlayer({
    required this.api,
    required this.mediaId,
    required this.cacheScope,
  });

  final ClaraApi api;
  final String mediaId;
  final String? cacheScope;

  @override
  State<_GalleryVideoPlayer> createState() => _GalleryVideoPlayerState();
}

class _GalleryVideoPlayerState extends State<_GalleryVideoPlayer> {
  static const _channel = MethodChannel('clara/video');
  VideoPlayerController? _controller;
  VideoPreviewStream? _stream;
  int? _port;
  Uri? _androidHls;
  String _status = '正在准备视频…';
  bool _failed = false;
  bool _wantOriginal = false;
  bool _originalReady = false;
  bool _originalAuthorized = false;
  bool _originalFailed = false;
  int _originalAttempt = 0;
  double? _originalProgress;
  Duration _previewPosition = Duration.zero;
  Duration _originalPosition = Duration.zero;
  Duration _originalStart = Duration.zero;
  Duration? _resumePreview;

  Future<void> _selectOriginal() async {
    final attempt = ++_originalAttempt;
    final position = _controller?.value.position ?? _previewPosition;
    setState(() {
      _wantOriginal = true;
      _originalReady = false;
      _originalAuthorized = false;
      _originalFailed = false;
      _originalProgress = null;
      _originalStart = position;
    });
    try {
      final type = await widget.api.mediaContentType(widget.mediaId);
      if (!type.startsWith('video/')) throw const HttpException('原片类型无效');
      if (!mounted || _originalAttempt != attempt) return;
      if (_stream == null) await _startStream();
      if (mounted && _originalAttempt == attempt) {
        setState(() => _originalAuthorized = true);
      }
    } catch (_) {
      if (mounted && _originalAttempt == attempt) {
        setState(() => _originalFailed = true);
      }
    }
  }

  void _returnToPreview() {
    final wasReady = _originalReady;
    ++_originalAttempt;
    setState(() {
      if (wasReady) _resumePreview = _originalPosition;
      _wantOriginal = false;
      _originalReady = false;
      _originalAuthorized = false;
      _originalFailed = false;
    });
    final controller = _controller;
    if (wasReady && controller != null) {
      unawaited(
        controller.seekTo(_originalPosition).then((_) {
          if (mounted && !_originalReady && _controller == controller) {
            return controller.play();
          }
        }),
      );
    }
  }

  Future<void> _startStream() async {
    if (_stream != null) return;
    final original = Uri.parse('${widget.api.baseUrl}/media/${widget.mediaId}');
    final stream = VideoPreviewStream(
      original,
      widget.api.mediaHeaders,
      cacheScope: widget.cacheScope,
    );
    _stream = stream;
    try {
      final port = await stream.start();
      if (!mounted || _stream != stream) return;
      _port = port;
      await _channel.invokeMethod<void>('openLoopback', port);
      if (mounted && _stream == stream) setState(() {});
    } catch (_) {
      if (_stream == stream) _closeStream();
      rethrow;
    }
  }

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    _setStatus('正在准备视频…');
    _closeStream();
    if (Platform.isAndroid) {
      try {
        await _startStream();
      } catch (_) {
        // Direct playback remains available if local streaming fails.
      }
    }
    if (!mounted) return;
    try {
      var result = await widget.api
          .preparePlayback(widget.mediaId)
          .timeout(const Duration(seconds: 12));
      for (
        var attempt = 0;
        result['status'] != 'ready' && attempt < 30;
        attempt++
      ) {
        if (!mounted) return;
        if (result['status'] == 'failed') break;
        _setStatus('正在生成视频预览…');
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!mounted) return;
        result = await widget.api
            .playbackStatus(widget.mediaId)
            .timeout(const Duration(seconds: 12));
      }
      if (mounted && result['status'] == 'ready') {
        final uri = Uri.parse(widget.api.baseUrl)
            .resolve(result['mediaUrl'] as String);
        if (_stream case final stream?) {
          final local = stream.preview(
            uri,
            mediaVersion: result['mediaVersion'] as String?,
            expiresAt: (result['expiresAt'] as num?)?.toInt(),
          );
          setState(() => _androidHls = local);
          return;
        }
        await _play(
          VideoPlayerController.networkUrl(uri, formatHint: VideoFormat.hls),
          onFailure: () => unawaited(_playOriginal()),
        );
        return;
      }
    } catch (_) {
      // Fall through to the original when preview generation is unavailable.
    }
    if (mounted) await _playOriginal();
  }

  void _fallbackFromAndroidHls(Uri local) {
    if (!mounted || _androidHls != local) return;
    setState(() => _androidHls = null);
    unawaited(_playOriginal());
  }

  Future<void> _playOriginal() async {
    _setStatus('正在尝试播放原视频…');
    final uri = Uri.parse('${widget.api.baseUrl}/media/${widget.mediaId}');
    try {
      await _play(
        VideoPlayerController.networkUrl(
          _stream?.original ?? uri,
          httpHeaders: _stream == null ? widget.api.mediaHeaders : const {},
        ),
      );
    } catch (_) {
      if (mounted) _setStatus('暂时无法播放此视频，请重试。', failed: true);
    }
  }

  Future<void> _play(
    VideoPlayerController controller, {
    VoidCallback? onFailure,
  }) async {
    try {
      await controller.initialize().timeout(const Duration(seconds: 15));
      if (!mounted) return unawaited(controller.dispose());
      await controller.play().timeout(const Duration(seconds: 5));
      if (controller.value.hasError) {
        throw StateError(controller.value.errorDescription ?? '视频播放失败');
      }
    } catch (_) {
      unawaited(controller.dispose());
      rethrow;
    }
    if (!mounted) return unawaited(controller.dispose());
    setState(() => _controller = controller);
    controller.addListener(() {
      if (!mounted || _controller != controller || !controller.value.hasError) {
        return;
      }
      _controller = null;
      unawaited(controller.dispose());
      if (onFailure != null) {
        onFailure();
      } else {
        _setStatus('视频播放中断，请重试。', failed: true);
      }
    });
  }

  void _setStatus(String value, {bool failed = false}) {
    if (!mounted) return;
    setState(() {
      _status = value;
      _failed = failed;
    });
  }

  void _closeStream() {
    _stream?.close();
    _stream = null;
    final port = _port;
    _port = null;
    if (port != null) {
      unawaited(_channel.invokeMethod<void>('closeLoopback', port));
    }
  }

  @override
  void dispose() {
    _closeStream();
    unawaited(_controller?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final local = _androidHls;
    final stream = _stream;
    final scope = widget.cacheScope;
    final attempt = _originalAttempt;
    final percent = _originalProgress;
    return Stack(
      fit: StackFit.expand,
      children: [
        // Keep the preview mounted while the original prepares its first frame.
        if (_wantOriginal &&
            _originalAuthorized &&
            !_originalFailed &&
            stream != null &&
            _port != null)
          Offstage(
            offstage: !_originalReady,
            child: AndroidHlsPlayer(
              key: ValueKey(attempt),
              url: stream.original,
              originalCacheKey: scope == null
                  ? ''
                  : jsonEncode([scope, widget.api.baseUrl, widget.mediaId]),
              initialPosition: _originalStart,
              suspended: !_originalReady,
              onPosition: (value) => _originalPosition = value,
              onStartupProgress: (value) {
                if (mounted && attempt == _originalAttempt) {
                  setState(() => _originalProgress = value);
                }
              },
              onFirstFrame: (_) {
                if (!mounted || attempt != _originalAttempt) return;
                unawaited(_controller?.pause());
                setState(() => _originalReady = true);
              },
              onError: () {
                if (!mounted || attempt != _originalAttempt) return;
                final wasReady = _originalReady;
                setState(() {
                  _originalReady = false;
                  _originalFailed = true;
                });
                if (wasReady) unawaited(_controller?.play());
              },
            ),
          ),
        Offstage(
          offstage: _originalReady,
          child: local == null
              ? _buildFallback()
              : AndroidHlsPlayer(
                  key: ValueKey(local),
                  url: local,
                  suspended: _originalReady,
                  resumePosition: _resumePreview,
                  onPosition: (position) => _previewPosition = position,
                  onError: () => _fallbackFromAndroidHls(local),
                ),
        ),
        if (Platform.isAndroid)
          Positioned(
            top: 8,
            right: 12,
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Colors.white,
                backgroundColor: Colors.black87,
              ),
              onPressed: _wantOriginal ? _returnToPreview : _selectOriginal,
              child: Text(_wantOriginal ? '返回预览' : '查看原片'),
            ),
          ),
        if (_wantOriginal && !_originalReady)
          Positioned(
            left: 0,
            right: 0,
            bottom: 60,
            child: Align(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: _originalFailed
                    ? TextButton(
                        onPressed: _selectOriginal,
                        child: const Text(
                          '原片加载失败 · 重试',
                          style: TextStyle(color: Colors.white),
                        ),
                      )
                    : _PhotoProgress(label: '加载原片', value: percent),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildFallback() {
    final controller = _controller;
    if (controller == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!_failed) const CircularProgressIndicator(color: Colors.white),
            const SizedBox(height: 16),
            Text(_status, style: const TextStyle(color: Colors.white)),
            if (_failed)
              TextButton(onPressed: _start, child: const Text('重试播放')),
          ],
        ),
      );
    }
    return CapsuleVideoLayout(
      aspectRatio: controller.value.aspectRatio,
      video: Stack(
        fit: StackFit.expand,
        children: [
          VideoPlayer(controller),
          Center(
            child: IconButton.filledTonal(
              onPressed: () => setState(
                () => controller.value.isPlaying
                    ? controller.pause()
                    : controller.play(),
              ),
              icon: Icon(
                controller.value.isPlaying ? Icons.pause : Icons.play_arrow,
              ),
            ),
          ),
        ],
      ),
      progress: VideoProgressIndicator(
        controller,
        allowScrubbing: true,
        padding: const EdgeInsets.symmetric(vertical: 18),
        colors: const VideoProgressColors(playedColor: Colors.red),
      ),
    );
  }
}
