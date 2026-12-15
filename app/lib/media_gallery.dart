import 'dart:async';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import 'capsule_video_layout.dart';

class GalleryAsset {
  const GalleryAsset({
    required this.id,
    required this.name,
    required this.kind,
    this.durationMs = 0,
  });

  final String id;
  final String name;
  final String kind;
  final int durationMs;

  bool get isVideo => kind == 'video';

  String get selectionKey => id;
}

class GalleryMediaGrid<T extends GalleryAsset> extends StatelessWidget {
  const GalleryMediaGrid({
    super.key,
    required this.controller,
    required this.assets,
    required this.order,
    required this.buildThumbnail,
    required this.onPreview,
    required this.onToggle,
    this.folders = const [],
    this.buildVideoLabel,
    this.trailing,
    this.showNames = false,
  });

  final ScrollController controller;
  final List<T> assets;
  final Map<String, int> order;
  final Widget Function(BuildContext, T) buildThumbnail;
  final ValueChanged<int> onPreview;
  final ValueChanged<T> onToggle;
  final List<Widget> folders;
  final Widget Function(BuildContext, T)? buildVideoLabel;
  final Widget? trailing;
  final bool showNames;

  @override
  Widget build(BuildContext context) => GridView.builder(
    controller: controller,
    padding: const EdgeInsets.all(4),
    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: 3,
      mainAxisSpacing: 4,
      crossAxisSpacing: 4,
    ),
    itemCount: folders.length + assets.length + (trailing == null ? 0 : 1),
    itemBuilder: (context, index) {
      if (index < folders.length) return folders[index];
      final position = index - folders.length;
      if (position == assets.length) return Center(child: trailing);
      final asset = assets[position];
      return Stack(
        key: ValueKey(asset.selectionKey),
        fit: StackFit.expand,
        children: [
          Semantics(
            button: true,
            label: '预览 ${asset.name}',
            child: InkWell(
              onTap: () => onPreview(position),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  buildThumbnail(context, asset),
                  if (showNames)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: ColoredBox(
                        color: Colors.black54,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(5, 3, 5, 4),
                          child: Text(
                            asset.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (asset.isVideo)
            Positioned(
              bottom: showNames ? 25 : 5,
              right: 6,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 2,
                  ),
                  child:
                      buildVideoLabel?.call(context, asset) ??
                      Text(
                        asset.durationMs > 0
                            ? _duration(asset.durationMs)
                            : '视频',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                        ),
                      ),
                ),
              ),
            ),
          Positioned(
            top: 0,
            right: 0,
            child: _SelectionButton(
              asset: asset,
              number: order[asset.selectionKey],
              onPressed: () => onToggle(asset),
            ),
          ),
        ],
      );
    },
  );
}

String _duration(int milliseconds) {
  final seconds = milliseconds ~/ 1000;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

class _SelectionButton extends StatelessWidget {
  const _SelectionButton({
    required this.asset,
    required this.number,
    required this.onPressed,
  });

  final GalleryAsset asset;
  final int? number;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: number == null ? '选择 ${asset.name}' : '取消选择 ${asset.name}',
      onPressed: onPressed,
      icon: Container(
        width: 28,
        height: 28,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: number == null ? Colors.black38 : colors.primaryContainer,
          border: Border.all(color: Colors.white, width: 1.5),
        ),
        child: number == null
            ? null
            : Text(
                '$number',
                style: TextStyle(
                  color: colors.onPrimaryContainer,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
      ),
    );
  }
}

class GallerySelectAllButton extends StatelessWidget {
  const GallerySelectAllButton({
    super.key,
    required this.allSelected,
    required this.selecting,
    required this.onPressed,
  });

  final bool allSelected;
  final bool selecting;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: selecting
        ? '正在加载当前筛选结果'
        : allSelected
        ? '取消选中当前筛选结果'
        : '选中当前筛选结果',
    child: TextButton.icon(
      onPressed: onPressed,
      icon: Icon(allSelected ? Icons.deselect : Icons.select_all, size: 18),
      label: Text(
        selecting
            ? '正在全选…'
            : allSelected
            ? '取消全选'
            : '全选',
      ),
    ),
  );
}

class GallerySelectionBar extends StatelessWidget {
  const GallerySelectionBar({
    super.key,
    required this.count,
    required this.action,
    required this.onPreview,
    required this.onConfirm,
  });

  final int count;
  final String action;
  final VoidCallback onPreview;
  final VoidCallback? onConfirm;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surfaceContainer,
    child: SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
        child: Row(
          children: [
            TextButton.icon(
              onPressed: count == 0 ? null : onPreview,
              icon: const Icon(Icons.visibility_outlined),
              label: const Text('预览'),
            ),
            const Spacer(),
            FilledButton(
              onPressed: count == 0 ? null : onConfirm,
              child: Text(count == 0 ? action : '$action（$count）'),
            ),
          ],
        ),
      ),
    ),
  );
}

Future<void> showGalleryPreview<T extends GalleryAsset>(
  BuildContext context, {
  required List<T> assets,
  required int initial,
  String Function(T asset)? titleBuilder,
  List<String> Function()? selected,
  ValueChanged<T>? onToggle,
  required Widget Function(BuildContext, T, bool) buildMedia,
  Widget Function(BuildContext, T)? buildAction,
}) {
  final snapshot = List<T>.of(assets);
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _GalleryViewer<T>(
        assets: snapshot,
        initial: initial,
        titleBuilder: titleBuilder,
        selected: selected,
        onToggle: onToggle,
        buildMedia: buildMedia,
        buildAction: buildAction,
      ),
    ),
  );
}

class _GalleryViewer<T extends GalleryAsset> extends StatefulWidget {
  const _GalleryViewer({
    required this.assets,
    required this.initial,
    required this.titleBuilder,
    required this.selected,
    required this.onToggle,
    required this.buildMedia,
    required this.buildAction,
  });

  final List<T> assets;
  final int initial;
  final String Function(T asset)? titleBuilder;
  final List<String> Function()? selected;
  final ValueChanged<T>? onToggle;
  final Widget Function(BuildContext, T, bool) buildMedia;
  final Widget Function(BuildContext, T)? buildAction;

  @override
  State<_GalleryViewer<T>> createState() => _GalleryViewerState<T>();
}

class _GalleryViewerState<T extends GalleryAsset>
    extends State<_GalleryViewer<T>> {
  late final _controller = PageController(initialPage: widget.initial);
  late int _index = widget.initial;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.assets[_index];
    final title = widget.titleBuilder?.call(active);
    final selection =
        widget.selected?.call().indexOf(active.selectionKey) ?? -1;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          title == null
              ? '${_index + 1} / ${widget.assets.length}'
              : '${_index + 1} / ${widget.assets.length} · $title',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (widget.buildAction case final buildAction?)
            KeyedSubtree(
              key: ValueKey(active.selectionKey),
              child: buildAction(context, active),
            ),
          if (widget.onToggle case final onToggle?)
            _SelectionButton(
              asset: active,
              number: selection < 0 ? null : selection + 1,
              onPressed: () => setState(() => onToggle(active)),
            ),
        ],
      ),
      body: PageView.builder(
        controller: _controller,
        itemCount: widget.assets.length,
        onPageChanged: (index) => setState(() => _index = index),
        itemBuilder: (context, index) => Center(
          child: widget.buildMedia(
            context,
            widget.assets[index],
            index == _index,
          ),
        ),
      ),
    );
  }
}

class GalleryVideoPreview extends StatefulWidget {
  const GalleryVideoPreview({
    super.key,
    required this.createController,
    this.poster,
    this.fallback,
    this.initializationTimeout,
  });

  final VideoPlayerController Function() createController;
  final Widget? poster;
  final Widget? fallback;
  final Duration? initializationTimeout;

  @override
  State<GalleryVideoPreview> createState() => _GalleryVideoPreviewState();
}

class _GalleryVideoPreviewState extends State<GalleryVideoPreview> {
  late final _controller = widget.createController();
  late final _ready = _initialize();

  Future<void> _initialize() {
    final ready = _controller.initialize();
    final timeout = widget.initializationTimeout;
    return timeout == null ? ready : ready.timeout(timeout);
  }

  @override
  void dispose() {
    unawaited(_controller.dispose());
    super.dispose();
  }

  Widget _pending(Widget indicator) => Stack(
    fit: StackFit.expand,
    children: [
      ?widget.poster,
      Center(child: indicator),
    ],
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<void>(
    future: _ready,
    builder: (_, snapshot) {
      const message = Text(
        '视频暂时无法预览',
        style: TextStyle(color: Colors.white, backgroundColor: Colors.black54),
      );
      if (snapshot.hasError) return widget.fallback ?? _pending(message);
      if (snapshot.connectionState != ConnectionState.done) {
        return _pending(const CircularProgressIndicator(color: Colors.white));
      }
      return ValueListenableBuilder<VideoPlayerValue>(
        valueListenable: _controller,
        child: VideoPlayer(_controller),
        builder: (_, value, player) {
          if (value.hasError) return widget.fallback ?? _pending(message);
          return CapsuleVideoLayout(
            aspectRatio: value.aspectRatio,
            video: Stack(
              alignment: Alignment.center,
              children: [
                player!,
                IconButton.filledTonal(
                  tooltip: value.isPlaying ? '暂停' : '播放',
                  onPressed: value.isPlaying
                      ? _controller.pause
                      : _controller.play,
                  icon: Icon(value.isPlaying ? Icons.pause : Icons.play_arrow),
                ),
              ],
            ),
            progress: VideoProgressIndicator(
              _controller,
              allowScrubbing: true,
              padding: const EdgeInsets.symmetric(vertical: 16),
            ),
          );
        },
      );
    },
  );
}
