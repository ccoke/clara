import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'android_hls_player.dart';
import 'api.dart';
import 'media_gallery.dart';
import 'video_preview_stream.dart';
import 'webdav_hls_status.dart';
import 'webdav_thumbnail.dart';

typedef WebDavBookmark = ({String sourceId, String path});

class WebDavGallerySource {
  const WebDavGallerySource(this.id, this.name, {this.previewEnabled});

  factory WebDavGallerySource.fromMap(Map<String, dynamic> item) =>
      WebDavGallerySource(
        '${item['id']}',
        '${item['name']}',
        previewEnabled: item['previewEnabled'] as bool?,
      );

  final String id;
  final String name;
  final bool? previewEnabled;
}

class WebDavGalleryAsset extends GalleryAsset {
  const WebDavGalleryAsset({
    required super.id,
    required super.name,
    required super.kind,
    required this.source,
    this.previewUrl,
    this.size,
  });

  final WebDavGallerySource source;
  final String? previewUrl;
  final int? size;

  @override
  String get selectionKey => '${source.id}\u0000$id';
}

Future<List<WebDavGalleryAsset>?> showWebDavGallery(
  BuildContext context, {
  required ClaraApi api,
  required List<WebDavGallerySource> sources,
  DateTime? initialDate,
  bool imagesOnly = false,
  String? cacheScope,
  List<WebDavBookmark> bookmarks = const [],
  Future<void> Function(List<WebDavBookmark>)? saveBookmarks,
}) => Navigator.of(context).push<List<WebDavGalleryAsset>>(
  MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => _WebDavGalleryPage(
      api: api,
      sources: sources,
      initialDate: initialDate,
      imagesOnly: imagesOnly,
      cacheScope: cacheScope,
      bookmarks: bookmarks,
      saveBookmarks: saveBookmarks,
    ),
  ),
);

class _WebDavGalleryPage extends StatefulWidget {
  const _WebDavGalleryPage({
    required this.api,
    required this.sources,
    required this.initialDate,
    required this.imagesOnly,
    required this.cacheScope,
    required this.bookmarks,
    required this.saveBookmarks,
  });

  final ClaraApi api;
  final List<WebDavGallerySource> sources;
  final DateTime? initialDate;
  final bool imagesOnly;
  final String? cacheScope;
  final List<WebDavBookmark> bookmarks;
  final Future<void> Function(List<WebDavBookmark>)? saveBookmarks;

  @override
  State<_WebDavGalleryPage> createState() => _WebDavGalleryPageState();
}

class _WebDavGalleryPageState extends State<_WebDavGalleryPage> {
  final _search = TextEditingController();
  late final _media = WebDavGalleryMedia(
    widget.api,
    cacheScope: widget.cacheScope,
  );
  final _scroll = ScrollController();
  final _selected = <String, WebDavGalleryAsset>{};
  final _assets = <WebDavGalleryAsset>[];
  final _folders = <({String name, String path})>[];
  late final _bookmarks = widget.bookmarks.toSet();
  final _paths = <String, String>{};
  late WebDavGallerySource _source = widget.sources.first;
  late DateTime? _date = widget.initialDate;
  bool _savingBookmark = false;
  Timer? _debounce;
  String get _path => _paths[_source.id] ?? '';
  bool get _searching => _query.isNotEmpty || _date != null;
  String _query = '';
  late String _kind = widget.imagesOnly ? 'image' : 'all';
  Object? _selectAllRequest;
  int _request = 0;
  int? _nextOffset;
  bool _loading = true;
  bool _failed = false;
  bool _indexing = false;
  bool _indexError = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_loadNearEnd);
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _scroll.dispose();
    _media.dispose();
    super.dispose();
  }

  void _showDirectory(String path) {
    FocusScope.of(context).unfocus();
    _debounce?.cancel();
    _search.clear();
    _query = '';
    _date = null;
    _paths[_source.id] = path;
    unawaited(_load());
  }

  void _switchSource(WebDavGallerySource source) {
    if (source.id == _source.id) return;
    _source = source;
    unawaited(_load());
  }

  Future<void> _pickDate() async {
    FocusScope.of(context).unfocus();
    final today = DateUtils.dateOnly(DateTime.now());
    final current = _date ?? widget.initialDate ?? today;
    final date = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(1900),
      lastDate: current.isAfter(today) ? current : today,
    );
    if (!mounted || date == null) return;
    _date = date;
    await _load();
  }

  Future<void> _toggleBookmark() async {
    if (_savingBookmark) return;
    final bookmark = (sourceId: _source.id, path: _path);
    final remove = _bookmarks.contains(bookmark);
    final updated = _bookmarks.toSet();
    if (remove) {
      updated.remove(bookmark);
    } else {
      updated.add(bookmark);
    }
    setState(() => _savingBookmark = true);
    try {
      await widget.saveBookmarks?.call(updated.toList());
      if (!mounted) return;
      setState(() {
        _bookmarks
          ..clear()
          ..addAll(updated);
      });
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('收藏未能保存，请重试')));
      }
    } finally {
      if (mounted) setState(() => _savingBookmark = false);
    }
  }

  Future<void> _openBookmarks() async {
    final sources = {for (final source in widget.sources) source.id: source};
    final visible = _bookmarks
        .where((item) => sources.containsKey(item.sourceId))
        .toList();
    final chosen = await showModalBottomSheet<WebDavBookmark>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: visible.isEmpty
            ? const Padding(
                padding: EdgeInsets.fromLTRB(20, 12, 20, 28),
                child: Text('暂无收藏目录，进入目录后点星标收藏。'),
              )
            : ListView(
                shrinkWrap: true,
                children: [
                  const ListTile(title: Text('收藏目录')),
                  for (final bookmark in visible)
                    ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(
                        bookmark.path.isEmpty ? '根目录' : bookmark.path,
                      ),
                      subtitle: Text(sources[bookmark.sourceId]!.name),
                      onTap: () => Navigator.pop(context, bookmark),
                    ),
                ],
              ),
      ),
    );
    if (!mounted || chosen == null) return;
    _source = sources[chosen.sourceId]!;
    _showDirectory(chosen.path);
  }

  void _updateSearch(String value) {
    final query = value.trim();
    if (query == _query) return;
    _debounce?.cancel();
    _query = query;
    if (query.isEmpty) {
      unawaited(_load());
      return;
    }
    ++_request;
    setState(_resetResults);
    _debounce = Timer(const Duration(milliseconds: 300), () => _load());
  }

  void _loadNearEnd() {
    if (_scroll.position.extentAfter < 420 &&
        !_failed &&
        _selectAllRequest == null) {
      unawaited(_load(more: true));
    }
  }

  void _resetResults() {
    _selectAllRequest = null;
    _assets.clear();
    _folders.clear();
    _nextOffset = null;
    _indexing = false;
    _indexError = false;
    _failed = false;
    _loading = true;
  }

  Future<void> _load({bool more = false}) async {
    final query = _query;
    final date = _date;
    final source = _source;
    final searching = _searching;
    final offset = more ? _nextOffset : 0;
    if (offset == null || (more && _loading)) return;
    _debounce?.cancel();
    final request = ++_request;
    setState(() {
      if (!more) _resetResults();
      _loading = true;
      _failed = false;
    });
    if (!more && _scroll.hasClients) _scroll.jumpTo(0);
    try {
      final List<Map<String, dynamic>> entries;
      int? nextOffset;
      var indexing = false;
      var indexError = false;
      if (!searching) {
        entries = await widget.api.browseWebDAV(source.id, _path);
      } else {
        final page = await widget.api.searchWebDAV(
          source.id,
          query,
          offset: offset,
          date: date,
        );
        entries = page.items;
        nextOffset = page.nextOffset;
        indexing = page.indexing;
        indexError = page.indexError;
      }
      if (!mounted || request != _request) return;
      final added = <WebDavGalleryAsset>[];
      setState(() {
        final seenIds = {
          for (final asset in _assets) asset.id,
          for (final folder in _folders) folder.path,
        };
        for (final item in entries) {
          final path = item['path'];
          if (path is! String || path.isEmpty || !seenIds.add(path)) continue;
          final name = item['name'] as String? ?? path.split('/').last;
          if (item['directory'] == true) {
            _folders.add((name: name, path: path));
          } else if (_mediaKind(name, item['contentType']) case final kind?) {
            final asset = WebDavGalleryAsset(
              id: path,
              name: name,
              kind: kind,
              source: source,
              previewUrl: item['previewUrl'] as String?,
              size: (item['size'] as num?)?.toInt(),
            );
            _assets.add(asset);
            added.add(asset);
          }
        }
        if (!searching) {
          _folders.sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          );
          _assets.sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          );
        }
        _nextOffset = nextOffset != null && nextOffset > offset
            ? nextOffset
            : null;
        _indexing = indexing;
        _indexError = indexError;
        _loading = false;
      });
      unawaited(_media.refreshHls(added));
    } catch (_) {
      if (!mounted || request != _request) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  void _toggle(WebDavGalleryAsset asset) {
    if (!mounted || _selectAllRequest != null) return;
    setState(() {
      if (_selected.remove(asset.selectionKey) == null) {
        _selected[asset.selectionKey] = asset;
      }
    });
  }

  Iterable<WebDavGalleryAsset> get _filteredAssets =>
      _kind == 'all' ? _assets : _assets.where((asset) => asset.kind == _kind);

  bool get _allSelected =>
      _nextOffset == null &&
      _filteredAssets.isNotEmpty &&
      _filteredAssets.every(
        (asset) => _selected.containsKey(asset.selectionKey),
      );

  bool get _canToggleAll =>
      !_loading &&
      _selectAllRequest == null &&
      !_indexing &&
      !_indexError &&
      (_nextOffset != null || _filteredAssets.isNotEmpty);

  Future<void> _toggleAll() async {
    if (!_canToggleAll) return;
    if (_allSelected) {
      setState(() {
        for (final asset in _filteredAssets) {
          _selected.remove(asset.selectionKey);
        }
      });
      return;
    }
    final request = Object();
    setState(() => _selectAllRequest = request);
    FocusScope.of(context).unfocus();
    while (_nextOffset != null) {
      await _load(more: true);
      if (!mounted || _selectAllRequest != request) return;
      if (_failed || _indexing || _indexError) break;
    }
    setState(() {
      _selectAllRequest = null;
      if (!_failed && !_indexing && !_indexError) {
        for (final asset in _filteredAssets) {
          _selected.putIfAbsent(asset.selectionKey, () => asset);
        }
      }
    });
  }

  Future<void> _preview(List<WebDavGalleryAsset> assets, int initial) {
    FocusScope.of(context).unfocus();
    return showGalleryPreview(
      context,
      assets: assets,
      initial: initial,
      selected: () => _selected.keys.toList(growable: false),
      onToggle: _toggle,
      buildMedia: _media.preview,
      buildAction: _media.action,
    );
  }

  Widget _folderTile(String name, String path) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainer,
      child: InkWell(
        onTap: () => _showDirectory(path),
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.folder_outlined, color: colors.primary),
              const SizedBox(height: 6),
              Text(
                name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _results() {
    final assets = _filteredAssets.toList(growable: false);
    final folders = !_searching || _kind == 'all' ? _folders : const [];
    final canLoadMore = _nextOffset != null;
    Widget? action;
    if (_loading) {
      action = const CircularProgressIndicator();
    } else if (_failed) {
      action = TextButton(
        onPressed: () => _load(more: canLoadMore),
        child: const Text('加载失败，重试'),
      );
    } else if (canLoadMore) {
      action = TextButton(
        onPressed: () => _load(more: true),
        child: const Text('加载更多'),
      );
    }
    if (assets.isEmpty && folders.isEmpty) {
      return Center(
        child:
            action ??
            Text(
              !_searching
                  ? '此目录没有可选素材'
                  : _indexError
                  ? '搜索索引暂不可用，稍后可刷新'
                  : _indexing
                  ? '索引正在建立，稍后可刷新'
                  : '没有匹配的素材',
            ),
      );
    }
    final order = {
      for (final (index, id) in _selected.keys.indexed) id: index + 1,
    };
    return GalleryMediaGrid<WebDavGalleryAsset>(
      controller: _scroll,
      assets: assets,
      folders: [
        for (final folder in folders) _folderTile(folder.name, folder.path),
      ],
      order: order,
      showNames: true,
      buildThumbnail: _media.thumbnail,
      buildVideoLabel: _media.videoLabel,
      onPreview: (index) => _preview(assets, index),
      onToggle: _toggle,
      trailing: action,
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
        title: widget.sources.length == 1
            ? Text(_source.name, overflow: TextOverflow.ellipsis)
            : PopupMenuButton<WebDavGallerySource>(
                tooltip: '切换来源',
                onSelected: _switchSource,
                itemBuilder: (_) => [
                  for (final source in widget.sources)
                    CheckedPopupMenuItem(
                      value: source,
                      checked: source.id == _source.id,
                      child: Text(source.name),
                    ),
                ],
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        _source.name,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const Icon(Icons.arrow_drop_down),
                  ],
                ),
              ),
        actions: [
          IconButton(
            tooltip: '收藏目录',
            onPressed: _openBookmarks,
            icon: const Icon(Icons.bookmarks_outlined),
          ),
          IconButton(
            tooltip: '刷新',
            onPressed: _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
        bottom: widget.imagesOnly
            ? null
            : TabBar(
                onTap: (index) {
                  final kind = ['all', 'image', 'video'][index];
                  if (_kind == kind) return;
                  setState(() {
                    _selectAllRequest = null;
                    _kind = kind;
                  });
                  if (_scroll.hasClients) _scroll.jumpTo(0);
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
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
              child: TextField(
                controller: _search,
                onChanged: _updateSearch,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) => _load(),
                decoration: InputDecoration(
                  hintText: '搜索此来源的文件名或路径',
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清除搜索',
                          icon: const Icon(Icons.clear),
                          onPressed: () {
                            _search.clear();
                            _updateSearch('');
                          },
                        ),
                  filled: true,
                  isDense: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  InputChip(
                    avatar: const Icon(Icons.calendar_today_outlined, size: 16),
                    label: Text(
                      _date == null
                          ? '按日期搜索'
                          : MaterialLocalizations.of(context)
                                .formatCompactDate(_date!),
                    ),
                    onPressed: _pickDate,
                    deleteButtonTooltipMessage: '清除日期筛选',
                    onDeleted: _date == null
                        ? null
                        : () {
                            _date = null;
                            unawaited(_load());
                          },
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
            if (!_searching)
              ListTile(
                dense: true,
                leading: _path.isEmpty
                    ? const Icon(Icons.folder_open)
                    : IconButton(
                        tooltip: '上一级目录',
                        onPressed: () => _showDirectory(
                          (_path.split('/')..removeLast()).join('/'),
                        ),
                        icon: const Icon(Icons.arrow_upward),
                      ),
                title: Text(
                  _path.isEmpty ? '全部文件夹' : _path.split('/').join(' / '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: IconButton(
                  tooltip:
                      _bookmarks.contains((sourceId: _source.id, path: _path))
                      ? '取消收藏当前目录'
                      : '收藏当前目录',
                  onPressed: _savingBookmark ? null : _toggleBookmark,
                  icon: Icon(
                    _bookmarks.contains((sourceId: _source.id, path: _path))
                        ? Icons.star
                        : Icons.star_outline,
                  ),
                ),
              )
            else if ((_indexing || _indexError) &&
                (_assets.isNotEmpty || _folders.isNotEmpty))
              ListTile(
                dense: true,
                title: Text(_indexError ? '搜索索引暂不可用' : '索引正在建立，稍后可刷新'),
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

String? _mediaKind(String name, Object? contentType) {
  if (contentType is String) {
    final mime = contentType.toLowerCase();
    if (mime.startsWith('image/')) return 'image';
    if (mime.startsWith('video/')) return 'video';
  }
  final extension = name.split('.').last.toLowerCase();
  if (const {
    'jpg',
    'jpeg',
    'png',
    'webp',
    'gif',
    'bmp',
    'tif',
    'tiff',
    'heic',
    'heif',
    'avif',
  }.contains(extension)) {
    return 'image';
  }
  if (const {
    'mp4',
    'm4v',
    'mov',
    'mkv',
    'webm',
    'avi',
    '3gp',
    'mpeg',
    'mpg',
    'mts',
    'm2ts',
  }.contains(extension)) {
    return 'video';
  }
  return null;
}

class WebDavGalleryMedia extends ChangeNotifier {
  WebDavGalleryMedia(this.api, {this.cacheScope});

  final ClaraApi api;
  final String? cacheScope;
  final _thumbnailQueue = WebDavThumbnailQueue();
  final _statuses = <(String, String), WebDavHlsStatus>{};
  final _requests = <(String, String), int>{};
  final _startingJobs = <(String, String)>{};
  final _assetChecks = <(String, String), Future<WebDavHlsStatus?>>{};
  Timer? _poll;
  bool _polling = false;
  int _request = 0;
  bool _closed = false;

  (String, String) _key(WebDavGalleryAsset asset) =>
      (asset.source.id, asset.id);

  WebDavHlsStatus? status(WebDavGalleryAsset asset) => _statuses[_key(asset)];

  @override
  void dispose() {
    _closed = true;
    _poll?.cancel();
    super.dispose();
  }

  Future<void> refreshHls(Iterable<WebDavGalleryAsset> assets) async {
    if (_closed) return;
    final pathsBySource = <String, Set<String>>{};
    for (final asset in assets) {
      if (!asset.isVideo || asset.source.id.isEmpty) continue;
      pathsBySource.putIfAbsent(asset.source.id, () => {}).add(asset.id);
    }
    await Future.wait([
      for (final MapEntry(key: sourceId, value: paths) in pathsBySource.entries)
        _refreshSource(sourceId, paths.toList()),
    ]);
  }

  Future<void> _refreshSource(String sourceId, List<String> paths) async {
    const batchSize = 100;
    for (var i = 0; i < paths.length && !_closed; i += batchSize) {
      final batch = paths
          .skip(i)
          .take(batchSize)
          .where(
            (path) =>
                !_startingJobs.contains((sourceId, path)) &&
                !_assetChecks.containsKey((sourceId, path)),
          )
          .toList();
      if (batch.isEmpty) continue;
      final request = ++_request;
      for (final path in batch) {
        _requests[(sourceId, path)] = request;
      }
      try {
        final statuses = await api
            .webDAVHlsStatuses(sourceId, batch)
            .timeout(const Duration(seconds: 8));
        if (_closed) return;
        var changed = false;
        for (final status in statuses) {
          final key = (sourceId, status.path);
          if (_requests[key] != request) continue;
          _statuses[key] = status;
          changed = true;
        }
        if (changed) {
          notifyListeners();
          _schedulePoll();
        }
      } catch (_) {
        // Opening a video retries the lookup while original playback remains available.
        return;
      }
    }
  }

  void _schedulePoll() {
    if (_closed ||
        _poll != null ||
        _polling ||
        !_statuses.values.any((status) => status.pending)) {
      return;
    }
    _poll = Timer(const Duration(seconds: 2), () => unawaited(_pollStatuses()));
  }

  Future<void> _pollStatuses() async {
    _poll = null;
    _polling = true;
    final pathsBySource = <String, List<String>>{};
    for (final entry in _statuses.entries) {
      if (!entry.value.pending) continue;
      final (sourceId, path) = entry.key;
      pathsBySource.putIfAbsent(sourceId, () => []).add(path);
    }
    try {
      await Future.wait([
        for (final MapEntry(key: sourceId, value: paths)
            in pathsBySource.entries)
          _refreshSource(sourceId, paths),
      ]);
    } finally {
      _polling = false;
      _schedulePoll();
    }
  }

  Future<WebDavHlsStatus?> _verifyAsset(WebDavGalleryAsset asset) {
    final key = _key(asset);
    return _assetChecks.putIfAbsent(
      key,
      () => _refreshAsset(asset).whenComplete(() {
        _assetChecks.remove(key);
      }),
    );
  }

  Future<WebDavHlsStatus?> _refreshAsset(
    WebDavGalleryAsset asset, {
    bool start = false,
  }) async {
    final key = _key(asset);
    if (_startingJobs.contains(key)) return _statuses[key];
    if (start) _startingJobs.add(key);
    final request = ++_request;
    _requests[key] = request;
    try {
      final status = await api
          .webDAVHlsStatus(asset.source.id, asset.id, start: start)
          .timeout(const Duration(seconds: 12));
      if (!_closed && request == _requests[key]) {
        _statuses[key] = status;
        notifyListeners();
        _schedulePoll();
      }
      return status;
    } finally {
      if (start) _startingJobs.remove(key);
    }
  }

  Widget videoLabel(BuildContext context, WebDavGalleryAsset asset) =>
      ListenableBuilder(
        listenable: this,
        builder: (_, _) => Text(
          status(asset)?.badge ?? '原片',
          style: const TextStyle(color: Colors.white, fontSize: 11),
        ),
      );

  Widget action(BuildContext context, WebDavGalleryAsset asset) =>
      asset.isVideo && asset.source.id.isNotEmpty
      ? _WebDavHlsAction(media: this, asset: asset)
      : const SizedBox.shrink();

  Widget preview(BuildContext context, WebDavGalleryAsset asset, bool active) {
    if (asset.source.id.isEmpty) return thumbnail(context, asset, large: true);
    final original = api.webDAVOriginalUri(asset.source.id, asset.id);
    if (asset.isVideo && active) {
      final poster = thumbnail(context, asset, large: true);
      final fallback = GalleryVideoPreview(
        key: ValueKey(asset.selectionKey),
        poster: poster,
        initializationTimeout: const Duration(seconds: 15),
        fallback: _WebDavCompatibilityPreview(
          api: api,
          asset: asset,
          poster: poster,
        ),
        createController: () => VideoPlayerController.networkUrl(
          original,
          httpHeaders: api.mediaHeaders,
        ),
      );
      return ListenableBuilder(
        listenable: this,
        builder: (_, _) {
          final rendition = status(asset);
          if (rendition == null || !rendition.ready) return fallback;
          final playlist = api.webDAVHlsPlaylist(asset.source.id, rendition);
          if (playlist == null) return fallback;
          return _WebDavHlsPreview(
            key: ValueKey(playlist),
            playlist: playlist,
            version: rendition.version!,
            media: this,
            asset: asset,
            original: original,
            poster: poster,
            fallback: fallback,
          );
        },
      );
    }
    if (active) {
      return InteractiveViewer(
        key: ValueKey(asset.selectionKey),
        maxScale: 4,
        clipBehavior: Clip.hardEdge,
        child: SizedBox.expand(
          child: Image.network(
            original.toString(),
            headers: api.mediaHeaders,
            fit: BoxFit.contain,
            loadingBuilder: (_, image, progress) => progress == null
                ? image
                : Stack(
                    fit: StackFit.expand,
                    children: [
                      thumbnail(context, asset, large: true),
                      const Center(
                        child: CircularProgressIndicator(color: Colors.white),
                      ),
                    ],
                  ),
            errorBuilder: (_, _, _) => Stack(
              fit: StackFit.expand,
              children: [
                thumbnail(context, asset, large: true),
                const Align(
                  alignment: Alignment.bottomCenter,
                  child: SafeArea(
                    child: Text(
                      '原图暂时无法预览',
                      style: TextStyle(color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return thumbnail(context, asset, large: true);
  }

  Widget thumbnail(
    BuildContext context,
    WebDavGalleryAsset asset, {
    bool large = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    final placeholder = ColoredBox(
      color: large ? Colors.black : colors.surfaceContainerHighest,
      child: Center(
        child: Icon(
          asset.isVideo ? Icons.videocam_outlined : Icons.image_outlined,
          color: large ? Colors.white70 : colors.onSurfaceVariant,
        ),
      ),
    );
    final uri = asset.source.previewEnabled == false
        ? null
        : api.webDAVThumbnailUri(asset.previewUrl);
    if (uri == null) {
      if (asset.source.previewEnabled == true &&
          (asset.size ?? 0) <= WebDavThumbnailQueue.maxSourceSize) {
        return WebDavGeneratedThumbnail(
          key: ValueKey(asset.selectionKey),
          queue: _thumbnailQueue,
          load: () => api.loadWebDAVThumbnail(asset.source.id, asset.id),
          placeholder: placeholder,
          fit: large ? BoxFit.contain : BoxFit.cover,
        );
      }
      return placeholder;
    }
    return Image.network(
      uri.toString(),
      headers: api.mediaHeaders,
      fit: large ? BoxFit.contain : BoxFit.cover,
      cacheWidth: large ? null : 320,
      frameBuilder: (_, image, frame, synchronous) =>
          synchronous || frame != null ? image : placeholder,
      errorBuilder: (_, _, _) => placeholder,
    );
  }
}

class _WebDavHlsAction extends StatefulWidget {
  const _WebDavHlsAction({required this.media, required this.asset});

  final WebDavGalleryMedia media;
  final WebDavGalleryAsset asset;

  @override
  State<_WebDavHlsAction> createState() => _WebDavHlsActionState();
}

class _WebDavHlsActionState extends State<_WebDavHlsAction> {
  bool _starting = false;
  bool _checking = true;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh({bool start = false}) async {
    if (start) setState(() => _starting = true);
    try {
      if (start) {
        await widget.media._refreshAsset(widget.asset, start: true);
      } else {
        await widget.media._verifyAsset(widget.asset);
      }
    } catch (error) {
      if (mounted && start) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              error is HttpException ? error.message : '无法开始 HLS 转码',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        if (_checking || _starting) {
          setState(() {
            _checking = false;
            _starting = false;
          });
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.media,
    builder: (_, _) {
      final status = widget.media.status(widget.asset);
      if (status?.ready == true) {
        return const Padding(
          padding: EdgeInsets.symmetric(horizontal: 8),
          child: Center(child: Text('HLS')),
        );
      }
      if (status?.pending == true || _starting) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Center(
            child: SizedBox(
              width: 96,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _starting ? '正在提交' : status!.detail,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 11),
                  ),
                  const SizedBox(height: 4),
                  LinearProgressIndicator(value: status?.progress),
                ],
              ),
            ),
          ),
        );
      }
      final failed = status?.failed == true;
      return Tooltip(
        message: failed ? (status?.error ?? '重试 HLS 转码') : '转换为 HLS',
        child: TextButton(
          onPressed: _checking ? null : () => unawaited(_refresh(start: true)),
          child: Text(failed ? '重试 HLS' : '转 HLS'),
        ),
      );
    },
  );
}

class _WebDavHlsPreview extends StatefulWidget {
  const _WebDavHlsPreview({
    super.key,
    required this.playlist,
    required this.version,
    required this.media,
    required this.asset,
    required this.original,
    required this.poster,
    required this.fallback,
  });

  final Uri playlist;
  final String version;
  final WebDavGalleryMedia media;
  final WebDavGalleryAsset asset;
  final Uri original;
  final Widget poster;
  final Widget fallback;

  @override
  State<_WebDavHlsPreview> createState() => _WebDavHlsPreviewState();
}

class _WebDavHlsPreviewState extends State<_WebDavHlsPreview> {
  static const _channel = MethodChannel('clara/video');
  VideoPreviewStream? _stream;
  int? _port;
  Uri? _local;
  bool _useNetwork = !Platform.isAndroid;
  bool _verified = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_verifySource());
  }

  Future<void> _verifySource() async {
    try {
      final fresh = await widget.media._verifyAsset(widget.asset);
      if (!mounted) return;
      final verified = fresh?.ready == true && fresh?.version == widget.version;
      setState(() {
        _verified = verified;
        _failed = !verified;
      });
      if (verified && !_useNetwork) await _start();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _start() async {
    final stream = VideoPreviewStream(
      widget.original,
      widget.media.api.mediaHeaders,
      cacheScope: widget.media.cacheScope,
    );
    _stream = stream;
    try {
      final port = await stream.start();
      if (!mounted) return;
      await _channel.invokeMethod<void>('openLoopback', port);
      if (!mounted) {
        unawaited(_closeLoopback(port));
        return;
      }
      _port = port;
      final local = stream.authenticatedWebDavPreview(
        widget.playlist,
        version: widget.version,
      );
      setState(() => _local = local);
    } catch (_) {
      _closeStream();
      if (mounted) setState(() => _useNetwork = true);
    }
  }

  static Future<void> _closeLoopback(int port) async {
    try {
      await _channel.invokeMethod<void>('closeLoopback', port);
    } on PlatformException {
      // Engine teardown releases loopback registrations.
    } on MissingPluginException {
      // Engine teardown releases loopback registrations.
    }
  }

  void _closeStream() {
    _stream?.close();
    _stream = null;
    if (_port case final port?) unawaited(_closeLoopback(port));
    _port = null;
  }

  @override
  void dispose() {
    _closeStream();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return widget.fallback;
    if (_verified && _useNetwork) {
      return GalleryVideoPreview(
        key: ValueKey(widget.playlist),
        poster: widget.poster,
        fallback: widget.fallback,
        initializationTimeout: const Duration(seconds: 15),
        createController: () => VideoPlayerController.networkUrl(
          widget.playlist,
          httpHeaders: widget.media.api.mediaHeaders,
          formatHint: VideoFormat.hls,
        ),
      );
    }
    if (_local case final local?) {
      return AndroidHlsPlayer(
        url: local,
        onError: () {
          _closeStream();
          setState(() => _failed = true);
        },
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.poster,
        const Center(child: CircularProgressIndicator(color: Colors.white)),
      ],
    );
  }
}

class _WebDavCompatibilityPreview extends StatefulWidget {
  const _WebDavCompatibilityPreview({
    required this.api,
    required this.asset,
    required this.poster,
  });

  final ClaraApi api;
  final WebDavGalleryAsset asset;
  final Widget poster;

  @override
  State<_WebDavCompatibilityPreview> createState() =>
      _WebDavCompatibilityPreviewState();
}

class _WebDavCompatibilityPreviewState
    extends State<_WebDavCompatibilityPreview> {
  final _client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  late final _video = _load();
  Directory? _staging;

  Future<File> _load() async {
    final uri = widget.api.webDAVVideoPreviewUri(
      widget.asset.source.id,
      widget.asset.id,
    );
    final request = await _client.getUrl(uri);
    request.followRedirects = false;
    widget.api.mediaHeaders.forEach(request.headers.set);
    final response = await request.close().timeout(const Duration(seconds: 95));
    if (response.statusCode != HttpStatus.ok ||
        response.headers.contentType?.mimeType != 'video/mp4') {
      throw const HttpException('无法生成兼容预览');
    }
    const limit = 12 * 1024 * 1024;
    if (response.contentLength > limit) {
      throw const HttpException('兼容预览过大');
    }
    final staging = await Directory.systemTemp.createTemp('clara-dav-preview-');
    _staging = staging;
    final file = File('${staging.path}/preview.mp4');
    final sink = file.openWrite();
    var total = 0;
    try {
      await for (final chunk in response.timeout(const Duration(seconds: 15))) {
        total += chunk.length;
        if (total > limit) throw const HttpException('兼容预览过大');
        sink.add(chunk);
        await sink.flush();
      }
    } finally {
      await sink.close();
    }
    return file;
  }

  @override
  void dispose() {
    _client.close(force: true);
    unawaited(_cleanup());
    super.dispose();
  }

  Future<void> _cleanup() async {
    try {
      await _video;
    } catch (_) {
      // A canceled download can still leave a temporary file to remove.
    }
    try {
      await _staging?.delete(recursive: true);
    } on FileSystemException {
      // The OS can reclaim this temporary directory.
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<File>(
    future: _video,
    builder: (_, snapshot) {
      final file = snapshot.data;
      if (file != null) {
        return Stack(
          fit: StackFit.expand,
          children: [
            GalleryVideoPreview(
              poster: widget.poster,
              createController: () => VideoPlayerController.file(file),
            ),
            const Align(
              alignment: Alignment.topCenter,
              child: Text(
                '兼容预览 · 最多前 30 秒',
                style: TextStyle(
                  color: Colors.white,
                  backgroundColor: Colors.black54,
                ),
              ),
            ),
          ],
        );
      }
      return Stack(
        fit: StackFit.expand,
        children: [
          widget.poster,
          Center(
            child: Text(
              snapshot.hasError ? '视频暂时无法预览' : '正在生成兼容预览…',
              style: const TextStyle(
                color: Colors.white,
                backgroundColor: Colors.black54,
              ),
            ),
          ),
        ],
      );
    },
  );
}
