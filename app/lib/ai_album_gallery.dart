import 'dart:async';

import 'package:flutter/material.dart';

import 'api.dart';
import 'media_gallery.dart';
import 'webdav_gallery.dart';

class AIAlbumGalleryAsset extends WebDavGalleryAsset {
  const AIAlbumGalleryAsset({
    required this.mediaId,
    required super.id,
    required super.name,
    required super.kind,
    required super.source,
    super.previewUrl,
  });

  final String mediaId;

  @override
  String get selectionKey => mediaId;
}

Future<List<AIAlbumGalleryAsset>?> showAIAlbumGallery(
  BuildContext context, {
  required ClaraApi api,
  required String timelineId,
  required int personId,
  required String personName,
  DateTime? initialDate,
  bool imagesOnly = false,
  String? cacheScope,
}) => Navigator.of(context).push<List<AIAlbumGalleryAsset>>(
  MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => _AIAlbumGallery(
      api: api,
      timelineId: timelineId,
      personId: personId,
      personName: personName,
      initialDate: initialDate,
      imagesOnly: imagesOnly,
      cacheScope: cacheScope,
    ),
  ),
);

class _AIAlbumGallery extends StatefulWidget {
  const _AIAlbumGallery({
    required this.api,
    required this.timelineId,
    required this.personId,
    required this.personName,
    required this.initialDate,
    required this.imagesOnly,
    required this.cacheScope,
  });

  final ClaraApi api;
  final String timelineId;
  final int personId;
  final String personName;
  final DateTime? initialDate;
  final bool imagesOnly;
  final String? cacheScope;

  @override
  State<_AIAlbumGallery> createState() => _AIAlbumGalleryState();
}

class _AIAlbumGalleryState extends State<_AIAlbumGallery> {
  static const _stickerLimit = 30;
  final _scroll = ScrollController();
  final _selected = <String, AIAlbumGalleryAsset>{};
  late final _media = WebDavGalleryMedia(
    widget.api,
    cacheScope: widget.cacheScope,
  );
  final _assets = <String, AIAlbumGalleryAsset>{};
  late DateTime? _date = widget.initialDate;
  late String _kind = widget.imagesOnly ? 'image' : 'all';
  int? _nextOffset;
  Object? _selectAllRequest;
  var _request = 0;
  var _loading = false;
  var _failed = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_loadNearEnd);
    unawaited(_load());
  }

  @override
  void dispose() {
    _scroll.dispose();
    _media.dispose();
    super.dispose();
  }

  void _loadNearEnd() {
    if (_scroll.position.extentAfter < 420 &&
        !_failed &&
        _selectAllRequest == null) {
      unawaited(_load(more: true));
    }
  }

  Future<void> _load({bool more = false}) async {
    final offset = more ? _nextOffset : 0;
    if (offset == null || (more && _loading)) return;
    final request = ++_request;
    setState(() {
      _loading = true;
      _failed = false;
      if (!more) {
        _selectAllRequest = null;
        _assets.clear();
        _nextOffset = null;
      }
    });
    if (!more && _scroll.hasClients) _scroll.jumpTo(0);
    try {
      final result = await widget.api.aiAlbumMedia(
        widget.timelineId,
        widget.personId,
        date: _date,
        kind: _kind,
        offset: offset,
      );
      if (!mounted || request != _request) return;
      final source = WebDavGallerySource(
        result.source['id'] as String? ?? '',
        widget.personName,
        previewEnabled: result.source['previewEnabled'] as bool?,
      );
      final items = result.items
          .map(
            (item) => AIAlbumGalleryAsset(
              mediaId: item['id'] as String,
              id: item['path'] as String,
              name: item['name'] as String,
              kind: item['mediaType'] as String,
              source: source,
              previewUrl: item['previewUrl'] as String?,
            ),
          )
          .toList(growable: false);
      setState(() {
        _assets.addEntries(
          items.map((asset) => MapEntry(asset.mediaId, asset)),
        );
        final next = result.nextOffset;
        _nextOffset = next != null && next > offset ? next : null;
        _loading = false;
      });
      unawaited(_media.refreshHls(items));
    } catch (_) {
      if (!mounted || request != _request) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<void> _pickDate() async {
    final today = DateUtils.dateOnly(DateTime.now());
    final current = _date ?? widget.initialDate ?? today;
    final earliest = DateTime(1900);
    final selected = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: current.isBefore(earliest) ? current : earliest,
      lastDate: current.isAfter(today) ? current : today,
    );
    if (!mounted || selected == null) return;
    _date = selected;
    await _load();
  }

  Widget _results() {
    final assets = _assets.values.toList(growable: false);
    final more = _nextOffset != null;
    Widget? action;
    if (_loading) {
      action = const CircularProgressIndicator();
    } else if (_failed) {
      action = TextButton(
        onPressed: () => _load(more: more),
        child: const Text('加载失败，重试'),
      );
    } else if (more) {
      action = TextButton(
        onPressed: () => _load(more: true),
        child: const Text('加载更多'),
      );
    }
    if (assets.isEmpty) {
      return Center(
        child: action ?? Text(_date == null ? '没有可选素材' : '该日期没有可选素材'),
      );
    }
    return GalleryMediaGrid<AIAlbumGalleryAsset>(
      controller: _scroll,
      assets: assets,
      order: {for (final (index, id) in _selected.keys.indexed) id: index + 1},
      showNames: true,
      buildThumbnail: _media.thumbnail,
      buildVideoLabel: _media.videoLabel,
      onPreview: (index) => _preview(assets, index),
      onToggle: _toggle,
      trailing: action,
    );
  }

  void _toggle(AIAlbumGalleryAsset asset) {
    if (_selectAllRequest != null) return;
    if (widget.imagesOnly &&
        !_selected.containsKey(asset.mediaId) &&
        _selected.length >= _stickerLimit) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('一次最多可选 30 项素材')));
      return;
    }
    setState(() {
      if (_selected.remove(asset.mediaId) == null) {
        _selected[asset.mediaId] = asset;
      }
    });
  }

  bool get _allSelected =>
      _nextOffset == null &&
      _assets.isNotEmpty &&
      _assets.keys.every(_selected.containsKey);

  bool get _canToggleAll =>
      !_loading &&
      _selectAllRequest == null &&
      (_assets.isNotEmpty || _nextOffset != null);

  Future<void> _toggleAll() async {
    if (!_canToggleAll) return;
    if (_allSelected) {
      setState(() {
        for (final id in _assets.keys) {
          _selected.remove(id);
        }
      });
      return;
    }
    final request = Object();
    setState(() => _selectAllRequest = request);
    while (_nextOffset != null) {
      await _load(more: true);
      if (!mounted || _selectAllRequest != request) return;
      if (_failed) break;
    }
    setState(() {
      _selectAllRequest = null;
      if (!_failed) {
        for (final asset in _assets.values) {
          _selected.putIfAbsent(asset.mediaId, () => asset);
        }
      }
    });
  }

  void _preview(List<AIAlbumGalleryAsset> assets, int index) {
    showGalleryPreview(
      context,
      assets: assets,
      initial: index,
      selected: () => _selected.keys.toList(growable: false),
      onToggle: _toggle,
      buildMedia: _media.preview,
      buildAction: _media.action,
    );
  }

  @override
  Widget build(BuildContext context) => DefaultTabController(
    length: 3,
    child: Scaffold(
      appBar: AppBar(
        leading: IconButton(
          tooltip: '关闭',
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.close),
        ),
        title: Text(widget.personName, overflow: TextOverflow.ellipsis),
        bottom: widget.imagesOnly
            ? null
            : TabBar(
                onTap: (index) {
                  final kind = ['all', 'image', 'video'][index];
                  if (kind == _kind) return;
                  _kind = kind;
                  unawaited(_load());
                },
                tabs: const [
                  Tab(text: '全部'),
                  Tab(text: '照片'),
                  Tab(text: '视频'),
                ],
              ),
      ),
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  if (_date != null)
                    InputChip(
                      avatar: const Icon(
                        Icons.calendar_today_outlined,
                        size: 18,
                      ),
                      label: Text(
                        MaterialLocalizations.of(context)
                            .formatCompactDate(_date!),
                      ),
                      tooltip: '更改日期',
                      deleteButtonTooltipMessage: '清除日期筛选',
                      onPressed: _pickDate,
                      onDeleted: () {
                        _date = null;
                        unawaited(_load());
                      },
                    )
                  else
                    ActionChip(
                      avatar: const Icon(
                        Icons.calendar_today_outlined,
                        size: 18,
                      ),
                      label: const Text('选择日期'),
                      onPressed: _pickDate,
                    ),
                  if (_date != null && !widget.imagesOnly)
                    GallerySelectAllButton(
                      allSelected: _allSelected,
                      selecting: _selectAllRequest != null,
                      onPressed: _canToggleAll ? _toggleAll : null,
                    ),
                ],
              ),
            ),
            Expanded(child: _results()),
          ],
        ),
      ),
      bottomNavigationBar: GallerySelectionBar(
        count: _selected.length,
        action: '导入',
        onPreview: () => _preview(_selected.values.toList(), 0),
        onConfirm: _selectAllRequest == null
            ? () => Navigator.pop(context, _selected.values.toList())
            : null,
      ),
    ),
  );
}
