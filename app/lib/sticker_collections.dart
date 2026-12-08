import 'dart:async';

import 'package:flutter/material.dart';

import 'api.dart';
import 'sticker_photo_import.dart';

List<Map<String, dynamic>> _rows(Object? value) =>
    value is List ? value.whereType<Map<String, dynamic>>().toList() : [];

String _errorText(Object error) => switch (error) {
  ClaraApiException() => error.message,
  FormatException() => error.message,
  _ => '操作失败，请检查连接或图片后重试。',
};

Future<List<Map<String, dynamic>>> _packs(ClaraApi api) async =>
    _rows((await api.instanceAdminJson('GET', '/stickers'))['items']);

class StickerCollections extends StatefulWidget {
  const StickerCollections({super.key, required this.api});
  final ClaraApi api;

  @override
  State<StickerCollections> createState() => _StickerCollectionsState();
}

class _StickerCollectionsState extends State<StickerCollections> {
  late Future<List<Map<String, dynamic>>> _items = _packs(widget.api);
  bool _creating = false;

  Future<void> _refresh() async {
    final items = _packs(widget.api);
    setState(() => _items = items);
    try {
      await items;
    } catch (_) {
      // The list displays its own error and retry action.
    }
  }

  Future<void> _create() async {
    final fields = await _editNames(context, title: '新建集合', label: '集合名称');
    if (!mounted || fields == null) return;
    setState(() => _creating = true);
    try {
      final pack = await widget.api.instanceAdminJson(
        'POST',
        '/sticker-packs',
        body: {'name': fields.name},
      );
      if (!mounted) return;
      if (pack['id'] != null) {
        await _open(pack);
      } else {
        await _refresh();
      }
    } catch (error) {
      if (mounted) _showMessage(context, _errorText(error));
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _open(Map<String, dynamic> pack) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _CollectionPage(api: widget.api, initial: pack),
      ),
    );
    if (mounted) await _refresh();
  }

  @override
  Widget build(BuildContext context) => _SettingsBody(
    onRefresh: _refresh,
    children: [
      Row(
        children: [
          Expanded(
            child: Text('表情集合', style: Theme.of(context).textTheme.titleLarge),
          ),
          FilledButton.icon(
            onPressed: _creating ? null : _create,
            icon: const Icon(Icons.add),
            label: const Text('新建集合'),
          ),
        ],
      ),
      const SizedBox(height: 12),
      FutureBuilder(
        future: _items,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const LinearProgressIndicator();
          }
          if (snapshot.hasError) {
            return _StatusCard(
              message: _errorText(snapshot.error!),
              retry: _refresh,
            );
          }
          final items = snapshot.data ?? [];
          if (items.isEmpty) {
            return const _StatusCard(message: '还没有表情集合。新建后即可批量添加照片。');
          }
          return Column(
            children: [
              for (final pack in items)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 6,
                    ),
                    leading: _StickerThumbnail(
                      api: widget.api,
                      item: _rows(pack['stickers']).firstOrNull,
                    ),
                    title: Text('${pack['name']}'),
                    subtitle: Text(
                      '${_rows(pack['stickers']).length} 个表情 · ${pack['enabled'] == true ? '已启用' : '已停用'}',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _creating ? null : () => _open(pack),
                  ),
                ),
            ],
          );
        },
      ),
    ],
  );
}

class _CollectionPage extends StatefulWidget {
  const _CollectionPage({required this.api, required this.initial});
  final ClaraApi api;
  final Map<String, dynamic> initial;

  @override
  State<_CollectionPage> createState() => _CollectionPageState();
}

class _CollectionPageState extends State<_CollectionPage> {
  late Map<String, dynamic> _pack = widget.initial;
  String get _id => '${_pack['id']}';
  String get _path => '/sticker-packs/${Uri.encodeComponent(_id)}';
  List<Map<String, dynamic>> get _items => _rows(_pack['stickers']);
  String? _pending;

  Future<void> _refresh() async {
    final packs = await _packs(widget.api);
    if (!mounted) return;
    final updated = packs.where((item) => item['id'] == _id).firstOrNull;
    if (updated == null) {
      Navigator.pop(context);
      return;
    }
    setState(() => _pack = updated);
  }

  Future<void> _run(String pending, Future<void> Function() action) async {
    if (_pending != null) return;
    setState(() => _pending = pending);
    try {
      await action();
    } catch (error) {
      if (mounted) _showMessage(context, _errorText(error));
    } finally {
      if (mounted) setState(() => _pending = null);
    }
  }

  Future<void> _manage(String action) async {
    if (action == 'rename') {
      final fields = await _editNames(
        context,
        title: '重命名集合',
        label: '集合名称',
        name: '${_pack['name']}',
      );
      if (!mounted || fields == null) return;
      await _update({'name': fields.name});
    } else if (await _confirmRemoval(
          context,
          '删除集合',
          '集合和其中的表情会从选择器中移除，历史评论仍可显示。',
        ) &&
        mounted) {
      await _run('正在删除集合…', () async {
        await widget.api.instanceAdminJson('DELETE', _path);
        if (mounted) Navigator.pop(context);
      });
    }
  }

  Future<void> _update(Map<String, dynamic> body) => _run('正在更新集合…', () async {
    await widget.api.instanceAdminJson('PATCH', _path, body: body);
    await _refresh();
  });

  Future<void> _manageSticker(Map<String, dynamic> item) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: _StickerThumbnail(api: widget.api, item: item),
              title: Text('${item['name']}'),
              subtitle: Text('${item['altText']}'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('编辑名称和朗读说明'),
              onTap: () => Navigator.pop(context, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.image_outlined),
              title: const Text('替换图片'),
              onTap: () => Navigator.pop(context, 'replace'),
            ),
            ListTile(
              leading: Icon(
                item['enabled'] == true
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
              ),
              title: Text(item['enabled'] == true ? '停用表情' : '启用表情'),
              onTap: () => Navigator.pop(context, 'toggle'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('移除表情'),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    final path = '/stickers/${Uri.encodeComponent('${item['id']}')}';
    switch (action) {
      case 'edit':
        final fields = await _editNames(
          context,
          title: '编辑表情',
          label: '表情名称',
          name: '${item['name']}',
          altText: '${item['altText']}',
        );
        if (!mounted || fields == null) return;
        await _run('正在更新表情…', () async {
          await widget.api.instanceAdminJson(
            'PATCH',
            path,
            body: {'name': fields.name, 'altText': fields.altText},
          );
          await _refresh();
        });
      case 'replace':
        await _add(item);
      case 'toggle':
        await _run('正在更新表情…', () async {
          await widget.api.instanceAdminJson(
            'PATCH',
            path,
            body: {'enabled': item['enabled'] != true},
          );
          await _refresh();
        });
      case 'delete':
        if (!await _confirmRemoval(context, '移除表情', '移除后，历史评论仍可显示该表情。') ||
            !mounted) {
          return;
        }
        await _run('正在移除表情…', () async {
          await widget.api.instanceAdminJson('DELETE', path);
          await _refresh();
        });
    }
  }

  Future<void> _add([Map<String, dynamic>? replace]) async {
    final source = await showModalBottomSheet<StickerPhotoSource>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(title: Text(replace == null ? '添加表情' : '选择一张新图片')),
            for (final source in StickerPhotoSource.values)
              ListTile(
                leading: Icon(source.icon),
                title: Text(source.label),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.pop(context, source),
              ),
          ],
        ),
      ),
    );
    if (!mounted || source == null) return;
    await _run('正在选择照片…', () async {
      final photos = await pickStickerPhotos(context, widget.api, source);
      if (!mounted || photos.isEmpty) return;
      if (replace != null && photos.length != 1) {
        throw const FormatException('替换表情时请选择一张照片。');
      }
      if (photos.length > 30) {
        throw const FormatException('一次最多选择 30 张照片。');
      }
      final uploaded = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => _StickerBatchPage(
            api: widget.api,
            packId: _id,
            photos: photos,
            existingNames: _items.map((item) => '${item['name']}').toSet(),
            capacity: replace == null ? 30 - _items.length : 1,
            replace: replace,
          ),
        ),
      );
      if (!mounted || uploaded != true) return;
      _showMessage(context, replace == null ? '表情已添加' : '表情图片已替换');
      await _refresh();
    });
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _pack['enabled'] == true;
    final idle = _pending == null;
    return Scaffold(
      appBar: AppBar(
        title: Text('${_pack['name']}'),
        actions: [
          PopupMenuButton(
            tooltip: '管理集合',
            enabled: idle,
            onSelected: _manage,
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'rename', child: Text('重命名集合')),
              PopupMenuItem(value: 'delete', child: Text('删除集合')),
            ],
          ),
        ],
      ),
      body: _SettingsBody(
        onRefresh: () => _run('正在刷新集合…', _refresh),
        children: [
          if (_pending case final pending?) ...[
            const LinearProgressIndicator(),
            Semantics(liveRegion: true, child: Text(pending)),
          ],
          Card(
            child: SwitchListTile(
              title: const Text('启用集合'),
              subtitle: Text(enabled ? '成员可在评论中选择此集合' : '已停用，历史评论仍可显示'),
              value: enabled,
              onChanged: idle ? (value) => _update({'enabled': value}) : null,
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            children: [
              Text(
                '表情 · ${_items.length}/30',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              FilledButton.icon(
                onPressed: idle && _items.length < 30 ? _add : null,
                icon: const Icon(Icons.add),
                label: const Text('添加表情'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_items.isEmpty)
            const _StatusCard(message: '集合里还没有表情。可从本机、NAS 或 AI 相册批量添加。')
          else
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: _items.length,
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 106,
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
                mainAxisExtent: 106,
              ),
              itemBuilder: (context, index) {
                final item = _items[index];
                final active = item['enabled'] == true;
                return Card(
                  margin: EdgeInsets.zero,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: idle ? () => _manageSticker(item) : null,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Opacity(
                            opacity: active ? 1 : .5,
                            child: _StickerThumbnail(
                              api: widget.api,
                              item: item,
                              size: 48,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${item['name']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (!active)
                            Text(
                              '已停用',
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

class _StickerBatchPage extends StatefulWidget {
  const _StickerBatchPage({
    required this.api,
    required this.packId,
    required this.photos,
    required this.existingNames,
    required this.capacity,
    this.replace,
  });

  final ClaraApi api;
  final String packId;
  final List<StickerPhoto> photos;
  final Set<String> existingNames;
  final int capacity;
  final Map<String, dynamic>? replace;

  @override
  State<_StickerBatchPage> createState() => _StickerBatchPageState();
}

class _StickerBatchPageState extends State<_StickerBatchPage> {
  final _drafts = <int, PreparedSticker>{};
  final _failures = <String>[];
  int _processed = 0;
  bool _uploading = false;
  String? _error;

  bool get _preparing => _processed < widget.photos.length;
  bool get _canUpload =>
      !_preparing &&
      !_uploading &&
      _drafts.isNotEmpty &&
      _drafts.length <= widget.capacity;

  @override
  void initState() {
    super.initState();
    unawaited(_prepare());
  }

  Future<void> _prepare() async {
    final used = widget.existingNames.map((name) => name.toLowerCase()).toSet();
    for (final (index, photo) in widget.photos.indexed) {
      if (!mounted) return;
      try {
        final png = await compressStickerPhoto(await photo.read());
        if (!mounted) return;
        final name =
            widget.replace?['name'] as String? ??
            _newStickerName(photo.name, used);
        final altText = widget.replace?['altText'] as String? ?? name;
        _drafts[index] = (name: name, altText: altText, png: png);
      } catch (error) {
        if (!mounted) return;
        final reason = error is FormatException ? error.message : '无法读取或解码图片。';
        _failures.add('${photo.name} · $reason');
      }
      setState(() => _processed++);
    }
  }

  Future<void> _edit(int index) async {
    final original = _drafts[index]!;
    final fields = await _editNames(
      context,
      title: '编辑表情',
      label: '表情名称',
      name: original.name,
      altText: original.altText,
    );
    if (!mounted || fields == null) return;
    final names = {
      ...widget.existingNames,
      for (final entry in _drafts.entries)
        if (entry.key != index) entry.value.name,
    };
    if (names.any((name) => name.toLowerCase() == fields.name.toLowerCase())) {
      _showMessage(context, '这个名称已在集合中使用。');
      return;
    }
    setState(
      () => _drafts[index] = (
        name: fields.name,
        altText: fields.altText!,
        png: original.png,
      ),
    );
  }

  Future<void> _upload() async {
    setState(() {
      _uploading = true;
      _error = null;
    });
    try {
      final replace = widget.replace;
      await widget.api.uploadInstanceStickerBatch(
        widget.packId,
        _drafts.values.toList(),
        replace: replace == null
            ? null
            : (
                id: replace['id'] as String,
                version: (replace['version'] as num).toInt(),
              ),
      );
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (mounted) {
        setState(() {
          _uploading = false;
          _error = _errorText(error);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_uploading,
    child: Scaffold(
      appBar: AppBar(title: Text(widget.replace == null ? '预览并添加' : '预览新图片')),
      body: _SettingsBody(
        children: [
          if (_preparing) ...[
            LinearProgressIndicator(value: _processed / widget.photos.length),
            const SizedBox(height: 8),
            Text('正在制作表情 · $_processed/${widget.photos.length}'),
          ] else
            Text(
              widget.replace == null
                  ? '照片已转换为静态表情。集合启用后，实例成员即可在评论中使用。'
                  : '替换后将使用新图片，历史评论仍显示原版本。',
            ),
          if (_drafts.length > widget.capacity)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text('集合还能添加 ${widget.capacity} 个表情，请移除多选的照片。'),
            ),
          for (final entry in _drafts.entries)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Image.memory(
                entry.value.png,
                width: 44,
                height: 44,
                fit: BoxFit.contain,
              ),
              title: Text(entry.value.name),
              subtitle: Text('${(entry.value.png.length / 1024).ceil()} KiB'),
              onTap: _preparing || _uploading || widget.replace != null
                  ? null
                  : () => _edit(entry.key),
              trailing: IconButton(
                tooltip: '移除 ${entry.value.name}',
                onPressed: _uploading
                    ? null
                    : () => setState(() => _drafts.remove(entry.key)),
                icon: const Icon(Icons.close),
              ),
            ),
          if (_failures.isNotEmpty)
            Card(
              child: ExpansionTile(
                title: Text('${_failures.length} 张照片处理失败'),
                children: [
                  for (final failure in _failures)
                    ListTile(title: Text(failure)),
                ],
              ),
            ),
          if (_error case final error?) _StatusCard(message: error),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            onPressed: _canUpload ? _upload : null,
            child: Text(
              _uploading
                  ? '正在上传…'
                  : widget.replace == null
                  ? '添加 ${_drafts.length} 个表情'
                  : '替换图片',
            ),
          ),
        ),
      ),
    ),
  );
}

String _newStickerName(String filename, Set<String> used) {
  final stem = filename.replaceFirst(RegExp(r'\.[^.]+$'), '').trim();
  final base = stem.isEmpty ? '表情' : stem;
  var candidate = String.fromCharCodes(base.runes.take(60));
  for (var number = 2; !used.add(candidate.toLowerCase()); number++) {
    final suffix = ' ($number)';
    candidate =
        '${String.fromCharCodes(base.runes.take(60 - suffix.length))}$suffix';
  }
  return candidate;
}

Future<({String name, String? altText})?> _editNames(
  BuildContext context, {
  required String title,
  required String label,
  String name = '',
  String? altText,
}) {
  final form = GlobalKey<FormState>();
  var currentName = name;
  var currentAlt = altText;
  return showDialog(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                autofocus: true,
                initialValue: name,
                maxLength: 60,
                decoration: InputDecoration(labelText: label),
                onChanged: (value) => currentName = value.trim(),
                validator: (value) =>
                    (value ?? '').trim().isEmpty ? '请填写$label' : null,
              ),
              if (altText != null)
                TextFormField(
                  initialValue: altText,
                  maxLength: 120,
                  decoration: const InputDecoration(labelText: '朗读说明'),
                  onChanged: (value) => currentAlt = value.trim(),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            if (form.currentState?.validate() != true) return;
            final alt = currentAlt;
            Navigator.pop(context, (
              name: currentName,
              altText: alt == '' ? currentName : alt,
            ));
          },
          child: const Text('保存'),
        ),
      ],
    ),
  );
}

Future<bool> _confirmRemoval(
  BuildContext context,
  String title,
  String message,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(title),
          ),
        ],
      ),
    ) ??
    false;

void _showMessage(BuildContext context, String message) =>
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));

class _SettingsBody extends StatelessWidget {
  const _SettingsBody({required this.children, this.onRefresh});

  final List<Widget> children;
  final Future<void> Function()? onRefresh;

  @override
  Widget build(BuildContext context) {
    final list = ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: children,
    );
    return SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: onRefresh == null
              ? list
              : RefreshIndicator(onRefresh: onRefresh!, child: list),
        ),
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.message, this.retry});

  final String message;
  final VoidCallback? retry;

  @override
  Widget build(BuildContext context) => Card(
    child: ListTile(
      title: Text(message),
      trailing: retry == null
          ? null
          : TextButton(onPressed: retry, child: const Text('重试')),
    ),
  );
}

class _StickerThumbnail extends StatelessWidget {
  const _StickerThumbnail({
    required this.api,
    required this.item,
    this.size = 40,
  });

  final ClaraApi api;
  final Map<String, dynamic>? item;
  final double size;

  @override
  Widget build(BuildContext context) {
    final id = item?['id'];
    final version = item?['version'];
    final fallback = Icon(Icons.emoji_emotions_outlined, size: size * .55);
    return SizedBox.square(
      dimension: size,
      child: id is String && version is num
          ? Image.network(
              api.stickerImage(id, version.toInt()).toString(),
              headers: api.mediaHeaders,
              fit: BoxFit.contain,
              cacheWidth: 192,
              errorBuilder: (_, _, _) => fallback,
            )
          : fallback,
    );
  }
}
