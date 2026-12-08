import 'package:flutter/material.dart';

import 'api.dart';
import 'capsule_gallery.dart';
import 'capsule_media_cache.dart';

class CapsuleTrashPage extends StatefulWidget {
  const CapsuleTrashPage({
    required this.api,
    required this.timelineName,
    required this.cacheScope,
    required this.dateLabel,
    required this.load,
    required this.canManage,
    required this.edit,
    required this.restore,
    required this.purge,
    required this.describeError,
    super.key,
  });

  final ClaraApi api;
  final String timelineName;
  final String? cacheScope;
  final String Function(DateTime?) dateLabel;
  final Future<List<CapsuleItem>> Function() load;
  final bool Function(CapsuleItem) canManage;
  final Future<void> Function(CapsuleItem) edit;
  final Future<void> Function(CapsuleItem) restore;
  final Future<void> Function(CapsuleItem) purge;
  final String Function(Object) describeError;

  @override
  State<CapsuleTrashPage> createState() => _CapsuleTrashPageState();
}

enum _Action { edit, restore, purge }

class _CapsuleTrashPageState extends State<CapsuleTrashPage> {
  List<CapsuleItem>? _items;
  String? _selectedId;
  String? _loadError;
  bool _loading = false;
  bool _busy = false;
  final _listStorage = PageStorageBucket();

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final items = await widget.load();
      if (!mounted) return;
      setState(() {
        _items = items;
        if (items.every((item) => item.id != _selectedId)) {
          _selectedId = null;
        }
      });
    } catch (error) {
      if (mounted) setState(() => _loadError = widget.describeError(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _run(CapsuleItem item, _Action action) async {
    if (_busy || _loading) return;
    if (action == _Action.purge && !await _confirmPurge(item)) return;
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      switch (action) {
        case _Action.edit:
          await widget.edit(item);
        case _Action.restore:
          await widget.restore(item);
        case _Action.purge:
          await widget.purge(item);
          if (!mounted) return;
          setState(() {
            _items = _items?.where((entry) => entry.id != item.id).toList();
            if (_selectedId == item.id) _selectedId = null;
          });
          _notice('胶囊已彻底删除');
      }
      if (mounted) await _refresh();
    } catch (error) {
      if (!mounted) return;
      _notice(widget.describeError(error));
      await _refresh();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirmPurge(CapsuleItem item) async {
    final colors = Theme.of(context).colorScheme;
    return await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('彻底删除胶囊？'),
            content: Text('「${item.title}」及其评论和互动记录将被永久删除，无法恢复。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: colors.error,
                  foregroundColor: colors.onError,
                ),
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('彻底删除'),
              ),
            ],
          ),
        ) ==
        true;
  }

  void _notice(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));

  @override
  Widget build(BuildContext context) {
    final selected = _items
        ?.where((item) => item.id == _selectedId)
        .firstOrNull;
    return PopScope(
      canPop: selected == null && !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy && selected != null) {
          setState(() => _selectedId = null);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(selected == null ? '回收站' : '胶囊预览'),
          leading: BackButton(
            onPressed: _busy
                ? () {}
                : selected == null
                ? () => Navigator.maybePop(context)
                : () => setState(() => _selectedId = null),
          ),
        ),
        body: Column(
          children: [
            if (_busy || _loading) const LinearProgressIndicator(),
            if (_loadError case final error?)
              ListTile(
                title: Text(error),
                trailing: TextButton(
                  onPressed: _busy ? null : _refresh,
                  child: const Text('重试'),
                ),
              ),
            Expanded(
              child: selected == null
                  ? _list(context)
                  : _detail(context, selected),
            ),
          ],
        ),
        bottomNavigationBar: selected != null && widget.canManage(selected)
            ? SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                  child: _actions(selected, detail: true),
                ),
              )
            : null,
      ),
    );
  }

  Widget _list(BuildContext context) {
    final items = _items;
    if (items == null) return const SizedBox.expand();
    final theme = Theme.of(context);
    return PageStorage(
      bucket: _listStorage,
      child: RefreshIndicator(
        onRefresh: _busy ? () async {} : _refresh,
        child: ListView.builder(
          key: const PageStorageKey('trash-list'),
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
          itemCount: items.isEmpty ? 2 : items.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 4, 12),
                child: Text(
                  '${widget.timelineName} · ${items.length} 个胶囊',
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              );
            }
            if (items.isEmpty) {
              return const Padding(
                padding: EdgeInsets.only(top: 68),
                child: Column(
                  children: [
                    Icon(Icons.delete_outline_rounded, size: 42),
                    SizedBox(height: 14),
                    Text('回收站是空的'),
                  ],
                ),
              );
            }
            final item = items[index - 1];
            return Card(
              key: ValueKey(item.id),
              margin: const EdgeInsets.only(bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: _busy
                        ? null
                        : () => setState(() => _selectedId = item.id),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: _summary(context, item)),
                          if (item.mediaIds.isNotEmpty) ...[
                            const SizedBox(width: 12),
                            _TrashCover(
                              key: ValueKey(item.mediaIds.first),
                              api: widget.api,
                              scope: widget.cacheScope,
                              mediaId: item.mediaIds.first,
                            ),
                          ] else ...[
                            const SizedBox(width: 8),
                            Icon(
                              Icons.chevron_right,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (widget.canManage(item)) ...[
                    const Divider(height: 1, indent: 14, endIndent: 14),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3,
                      ),
                      child: _actions(item),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _summary(
    BuildContext context,
    CapsuleItem item, {
    bool detail = false,
  }) {
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 7,
      children: [
        Text(widget.dateLabel(item.eventDate), style: secondary),
        Text(
          item.title,
          style: detail
              ? theme.textTheme.headlineSmall
              : theme.textTheme.titleMedium,
        ),
        if (item.body.trim().isNotEmpty)
          Text(
            item.body,
            maxLines: detail ? null : 2,
            overflow: detail ? null : TextOverflow.ellipsis,
          ),
        if (detail)
          if (item.location case final location?)
            Text('地点 · ${location.displayName}', style: secondary),
        if (item.mediaIds.isNotEmpty || item.milestone)
          Text(
            [
              if (item.mediaIds.isNotEmpty) '${item.mediaIds.length} 项素材',
              if (item.milestone) '里程碑',
            ].join(' · '),
            style: secondary,
          ),
        if (item.pendingSync)
          Text(item.syncConflict ? '需要处理同步冲突' : '等待同步', style: secondary),
      ],
    );
  }

  Widget _detail(BuildContext context, CapsuleItem item) => ListView(
    padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
    children: [
      _summary(context, item, detail: true),
      if (item.mediaIds.isNotEmpty) ...[
        const SizedBox(height: 18),
        CapsuleGallery(
          api: widget.api,
          mediaIds: item.mediaIds,
          cacheScope: widget.cacheScope,
          grid: true,
        ),
      ],
    ],
  );

  Widget _actions(CapsuleItem item, {bool detail = false}) {
    final blocked = _busy || _loading;
    final canMove = !item.pendingSync && !blocked;
    final canEdit = !blocked && (!item.pendingSync || item.syncConflict);
    final editLabel = item.syncConflict ? '处理冲突' : '编辑';
    final edit = OutlinedButton.icon(
      onPressed: canEdit ? () => _run(item, _Action.edit) : null,
      icon: const Icon(Icons.edit_outlined, size: 17),
      label: Text(editLabel),
    );
    final menu = PopupMenuButton<_Action>(
      tooltip: '更多操作',
      enabled: !blocked,
      icon: const Icon(Icons.more_horiz),
      onSelected: (action) => _run(item, action),
      itemBuilder: (context) => [
        if (!detail)
          PopupMenuItem(
            value: _Action.edit,
            enabled: canEdit,
            child: Text(editLabel),
          ),
        PopupMenuItem(
          value: _Action.purge,
          enabled: canMove,
          child: Text(
            '彻底删除',
            style: canMove
                ? TextStyle(color: Theme.of(context).colorScheme.error)
                : null,
          ),
        ),
      ],
    );
    return Row(
      spacing: 8,
      children: [
        if (detail) Expanded(child: edit),
        if (!detail) const Spacer(),
        if (detail)
          Expanded(
            child: FilledButton.icon(
              onPressed: canMove ? () => _run(item, _Action.restore) : null,
              icon: const Icon(Icons.restore, size: 18),
              label: const Text('恢复'),
            ),
          )
        else
          TextButton.icon(
            onPressed: canMove ? () => _run(item, _Action.restore) : null,
            icon: const Icon(Icons.restore, size: 17),
            label: const Text('恢复'),
          ),
        menu,
      ],
    );
  }
}

class _TrashCover extends StatefulWidget {
  const _TrashCover({
    required this.api,
    required this.scope,
    required this.mediaId,
    super.key,
  });

  final ClaraApi api;
  final String? scope;
  final String mediaId;

  @override
  State<_TrashCover> createState() => _TrashCoverState();
}

class _TrashCoverState extends State<_TrashCover> {
  late final Future<CapsuleMediaPreview>? _preview = widget.scope == null
      ? null
      : CapsuleMediaCache.shared.load(
          scope: widget.scope!,
          api: widget.api,
          mediaId: widget.mediaId,
        );

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(10),
    child: SizedBox.square(
      dimension: 64,
      child: FutureBuilder(
        future: _preview,
        builder: (context, snapshot) {
          final thumbnail = snapshot.data?.thumbnail;
          if (thumbnail != null) {
            return Image.memory(thumbnail, fit: BoxFit.cover);
          }
          return ColoredBox(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: Icon(
              snapshot.data?.isVideo == true
                  ? Icons.videocam_outlined
                  : Icons.photo_outlined,
            ),
          );
        },
      ),
    ),
  );
}
