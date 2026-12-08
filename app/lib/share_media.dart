import 'package:flutter/material.dart';

import 'api.dart';
import 'capsule_gallery.dart';
import 'capsule_media_cache.dart';
import 'share_models.dart';

class ShareMediaPicker extends StatefulWidget {
  const ShareMediaPicker({
    required this.api,
    required this.capsule,
    required this.selection,
    required this.cacheScope,
    super.key,
  });

  final ClaraApi api;
  final ShareCapsule capsule;
  final List<String> selection;
  final String? cacheScope;

  @override
  State<ShareMediaPicker> createState() => _ShareMediaPickerState();
}

class _ShareMediaPickerState extends State<ShareMediaPicker> {
  late final _selected = widget.selection.toSet();

  @override
  Widget build(BuildContext context) {
    final ids = widget.capsule.mediaIds ?? const <String>[];
    return Scaffold(
      appBar: AppBar(title: const Text('选择分享素材')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          Text(
            widget.capsule.title,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 6),
          const Text('点图片或视频预览，点右上角勾选。'),
          Row(
            children: [
              TextButton(
                onPressed: _selected.length == ids.length
                    ? null
                    : () => setState(() => _selected.addAll(ids)),
                child: const Text('全选'),
              ),
              TextButton(
                onPressed: _selected.isEmpty
                    ? null
                    : () => setState(_selected.clear),
                child: const Text('清空'),
              ),
            ],
          ),
          ShareMediaGrid(
            api: widget.api,
            ids: ids,
            selection: _selected,
            cacheScope: widget.cacheScope,
            onChanged: (id, checked) => setState(() {
              if (checked) {
                _selected.add(id);
              } else {
                _selected.remove(id);
              }
            }),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            onPressed: () =>
                Navigator.pop(context, ids.where(_selected.contains).toList()),
            child: Text('完成 · 已选 ${_selected.length}/${ids.length}'),
          ),
        ),
      ),
    );
  }
}

class ShareMediaGrid extends StatelessWidget {
  const ShareMediaGrid({
    required this.api,
    required this.ids,
    required this.selection,
    required this.cacheScope,
    required this.onChanged,
    super.key,
  });

  final ClaraApi api;
  final List<String> ids;
  final Set<String> selection;
  final String? cacheScope;
  final void Function(String, bool)? onChanged;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 8,
    children: [
      if (ids.isNotEmpty)
        CapsuleGallery(
          api: api,
          mediaIds: ids,
          cacheScope: cacheScope,
          grid: true,
          selectedMediaIds: selection,
          onMediaSelection: onChanged,
        ),
      if (selection.isEmpty) const Text('仅分享胶囊文字和地点（如有）'),
    ],
  );
}

class CapsuleSharedMediaGallery extends StatefulWidget {
  const CapsuleSharedMediaGallery({
    required this.api,
    required this.capsule,
    required this.cacheScope,
    required this.refresh,
    required this.openCollection,
    super.key,
  });

  final ClaraApi api;
  final CapsuleItem capsule;
  final String? cacheScope;
  final Listenable refresh;
  final Future<void> Function(String) openCollection;

  @override
  State<CapsuleSharedMediaGallery> createState() =>
      _CapsuleSharedMediaGalleryState();
}

class _CapsuleSharedMediaGalleryState extends State<CapsuleSharedMediaGallery> {
  late Future<List<SharedCapsuleMedia>> _status = _load();

  Future<List<SharedCapsuleMedia>> _load() =>
      widget.api.capsuleSharedMedia(widget.capsule.id);

  void _refresh() {
    final next = _load();
    setState(() {
      _status = next;
    });
  }

  @override
  void initState() {
    super.initState();
    widget.refresh.addListener(_refresh);
  }

  @override
  void didUpdateWidget(covariant CapsuleSharedMediaGallery oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.refresh != oldWidget.refresh) {
      oldWidget.refresh.removeListener(_refresh);
      widget.refresh.addListener(_refresh);
    }
    if (widget.capsule.id != oldWidget.capsule.id ||
        widget.capsule.version != oldWidget.capsule.version ||
        widget.api != oldWidget.api) {
      _status = _load();
    }
  }

  @override
  void dispose() {
    widget.refresh.removeListener(_refresh);
    super.dispose();
  }

  Future<void> _showCollections(List<SharedCapsuleMedia> collections) async {
    final chosen = await showModalBottomSheet<SharedCapsuleMedia>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheet) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.only(bottom: 20),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Text('正在分享的素材', style: Theme.of(sheet).textTheme.titleLarge),
          ),
          for (final collection in collections)
            ListTile(
              leading: const Icon(Icons.link),
              title: Text(collection.name),
              subtitle: Text(
                '素材 ${widget.capsule.mediaIds.indexed.where((entry) => collection.mediaIds.contains(entry.$2)).map((entry) => entry.$1 + 1).join('、')}',
              ),
              trailing: collection.canManage
                  ? const Icon(Icons.chevron_right)
                  : null,
              onTap: collection.canManage
                  ? () => Navigator.pop(sheet, collection)
                  : null,
            ),
        ],
      ),
    );
    if (!mounted || chosen == null) return;
    await widget.openCollection(chosen.id);
    if (mounted) _refresh();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _status,
    builder: (context, snapshot) {
      final ids = widget.capsule.mediaIds;
      final collections = (snapshot.data ?? const <SharedCapsuleMedia>[])
          .where((collection) => ids.any(collection.mediaIds.contains))
          .toList();
      final shared = {
        for (final id in ids)
          if (collections.any((collection) => collection.mediaIds.contains(id)))
            id,
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (shared.isNotEmpty)
            TextButton.icon(
              onPressed: () => _showCollections(collections),
              icon: const Icon(Icons.link, size: 18),
              label: Text('${shared.length} 项正在分享'),
            ),
          CapsuleGallery(
            api: widget.api,
            mediaIds: ids,
            grid: true,
            cacheScope: widget.cacheScope,
            sharedMediaIds: shared,
          ),
        ],
      );
    },
  );
}

class ShareMediaCover extends StatefulWidget {
  const ShareMediaCover({
    required this.api,
    required this.cacheScope,
    required this.mediaId,
    this.size = 40,
    super.key,
  });

  final ClaraApi api;
  final String? cacheScope;
  final String mediaId;
  final double size;

  @override
  State<ShareMediaCover> createState() => _ShareMediaCoverState();
}

class _ShareMediaCoverState extends State<ShareMediaCover> {
  late final Future<CapsuleMediaPreview>? _preview = widget.cacheScope == null
      ? null
      : CapsuleMediaCache.shared.load(
          scope: widget.cacheScope!,
          api: widget.api,
          mediaId: widget.mediaId,
        );

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(8),
    child: SizedBox.square(
      dimension: widget.size,
      child: FutureBuilder(
        future: _preview,
        builder: (context, snapshot) {
          final preview = snapshot.data;
          final thumbnail = preview?.thumbnail;
          if (thumbnail != null) {
            return Stack(
              fit: StackFit.expand,
              children: [
                Image.memory(thumbnail, fit: BoxFit.cover),
                if (preview!.isVideo)
                  const Center(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.play_arrow_rounded,
                        size: 20,
                        color: Colors.white,
                        semanticLabel: '视频',
                      ),
                    ),
                  ),
              ],
            );
          }
          return ColoredBox(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: Icon(
              preview?.isVideo == true
                  ? Icons.videocam_outlined
                  : Icons.image_outlined,
              size: 18,
            ),
          );
        },
      ),
    ),
  );
}
