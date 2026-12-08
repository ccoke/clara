import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'capsule_gallery.dart';
import 'share_models.dart';
import 'share_media.dart';
import 'form_routes.dart';

const _validityDays = [7, 30, 90, 365, 0];

class ShareCollectionsPage extends StatefulWidget {
  const ShareCollectionsPage({super.key, required this.api, this.cacheScope});
  final ClaraApi api;
  final String? cacheScope;

  @override
  State<ShareCollectionsPage> createState() => _ShareCollectionsPageState();
}

class _ShareCollectionsPageState extends State<ShareCollectionsPage> {
  ShareStatus _filter = ShareStatus.active;
  late Future<List<ShareCollection>> _collections = widget.api.shares();

  Future<void> _reload() async {
    final refresh = widget.api.shares();
    setState(() {
      _collections = refresh;
    });
    try {
      await refresh;
    } catch (_) {
      // The list's FutureBuilder displays the failure and retry action.
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('分享管理')),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: SegmentedButton<ShareStatus>(
            segments: [
              for (final status in ShareStatus.values)
                ButtonSegment(value: status, label: Text(status.label)),
            ],
            selected: {_filter},
            showSelectedIcon: false,
            onSelectionChanged: (selection) {
              setState(() => _filter = selection.single);
            },
          ),
        ),
        Expanded(
          child: FutureBuilder(
            future: _collections,
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return const Center(child: CircularProgressIndicator());
              }
              if (snapshot.hasError) {
                return _ShareLoadError(
                  error: snapshot.error!,
                  onRetry: _reload,
                );
              }
              final collections = snapshot.data!
                  .where((item) => item.status == _filter)
                  .toList();
              return RefreshIndicator(
                onRefresh: _reload,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  children: [
                    if (collections.isEmpty)
                      Card(
                        child: ListTile(
                          title: Text('没有${_filter.label}的分享合集'),
                          subtitle: _filter == ShareStatus.active
                              ? const Text('从时间线或胶囊的分享入口创建合集。')
                              : null,
                        ),
                      ),
                    for (final item in collections)
                      Card(
                        child: ListTile(
                          leading: const Icon(
                            Icons.collections_bookmark_outlined,
                          ),
                          title: Text(item.name),
                          subtitle: _CollectionSummary(item: item),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () async {
                            await Navigator.of(context).push<void>(
                              MaterialPageRoute(
                                builder: (_) => ShareDetailPage(
                                  api: widget.api,
                                  collectionId: item.id,
                                  cacheScope: widget.cacheScope,
                                ),
                              ),
                            );
                            if (mounted) await _reload();
                          },
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    ),
  );
}

class ShareComposer extends StatefulWidget {
  const ShareComposer({
    super.key,
    required this.api,
    this.timeline,
    this.capsule,
    this.cacheScope,
  }) : assert((timeline == null) != (capsule == null));

  final ClaraApi api;
  final Timeline? timeline;
  final CapsuleItem? capsule;
  final String? cacheScope;

  @override
  State<ShareComposer> createState() => _ShareComposerState();
}

class _ShareComposerState extends State<ShareComposer> {
  late var _choices = _load();
  late final _name = TextEditingController(
    text: widget.timeline?.name ?? widget.capsule!.title,
  );
  final _selected = <String>{};
  ShareCollection? _destination;
  bool _destinationChosen = false;
  bool _customizing = false;
  bool _selectedOnly = false;
  String _query = '';
  bool _generatePassword = false;
  final _media = <String, List<String>>{};
  int _days = 30;
  bool _initialized = false;
  bool _busy = false;
  String? _error;

  Future<
    (
      List<ShareCollection>,
      List<ShareCapsule>,
      ({bool permanent, bool generatePassword}),
    )
  >
  _load() async {
    final (collections, eligible, options) = await (
      widget.api.shares(),
      widget.api.eligibleShareCapsules(),
      widget.api.shareLinkOptions(),
    ).wait;
    final pickable = eligible
        .where(
          (item) => widget.timeline == null
              ? item.id == widget.capsule!.id
              : item.timelineId == widget.timeline!.id,
        )
        .toList();
    final active = collections.where(
      (item) => item.status == ShareStatus.active,
    );
    final summary = _destinationChosen
        ? active.where((item) => item.id == _destination?.id).firstOrNull
        : _defaultDestination(active, pickable, eligible);
    final detail = summary == null ? null : await widget.api.share(summary.id);
    if (mounted) {
      _destination = detail?.status == ShareStatus.active ? detail : null;
    }
    return (collections, pickable, options);
  }

  ShareCollection? _defaultDestination(
    Iterable<ShareCollection> active,
    List<ShareCapsule> pickable,
    List<ShareCapsule> eligible,
  ) {
    if (pickable.isEmpty) return null;
    final capsuleIds = pickable.map((item) => item.id).toSet();
    ShareCollection? preferred;
    var mostMatches = -1;
    // The API returns collections newest first, which also breaks ties.
    for (final item in active) {
      final matches = item.capsuleIds.where(capsuleIds.contains).length;
      if (matches > mostMatches) {
        preferred = item;
        mostMatches = matches;
      }
    }
    if (mostMatches == 0 && widget.capsule != null) {
      final timelineId = pickable.first.timelineId;
      final relatedIds = eligible
          .where((item) => item.timelineId == timelineId)
          .map((item) => item.id)
          .toSet();
      return active
              .where((item) => item.capsuleIds.any(relatedIds.contains))
              .firstOrNull ??
          preferred;
    }
    return preferred;
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  List<String> _selectionFor(ShareCapsule item) => _availableSelection(
    item,
    _media[item.id] ?? _destination?.mediaSelections[item.id],
  );

  Future<void> _pickMedia(ShareCapsule item) async {
    final chosen = await _showMediaPicker(
      context,
      widget.api,
      widget.cacheScope,
      item,
      _selectionFor(item),
    );
    if (mounted && chosen != null) {
      setState(() => _media[item.id] = chosen);
    }
  }

  Future<void> _changeDestination(ShareCollection? summary) async {
    if (summary == null) {
      setState(() {
        _destination = null;
        _destinationChosen = true;
        _error = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final destination = await widget.api.share(summary.id);
      if (mounted) {
        setState(() {
          if (destination.status == ShareStatus.active) {
            _destination = destination;
            _destinationChosen = true;
          } else {
            _error = '这个合集的分享链接已失效，请选择其他合集。';
          }
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit(List<ShareCapsule> pickable) async {
    if (_busy || _selected.isEmpty) return;
    final destination = _destination;
    final included = pickable
        .where((item) => _selected.contains(item.id))
        .toList();
    if (included.isEmpty || included.any((item) => item.mediaIds == null)) {
      return;
    }
    final selections = {
      for (final item in included)
        if (destination == null ||
            !destination.capsuleIds.contains(item.id) ||
            _media.containsKey(item.id))
          item.id: _selectionFor(item),
    };
    final name = _name.text.trim();
    if (destination == null && (name.isEmpty || name.runes.length > 80)) {
      setState(() => _error = name.isEmpty ? '请输入合集名称。' : '合集名称最多 80 个字符。');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = destination == null
          ? await widget.api.createShare(
              name: name,
              capsuleIds: included.map((item) => item.id).toList(),
              expiresInDays: _days,
              generatePassword: _generatePassword,
              mediaSelections: selections,
            )
          : await widget.api.updateShare(
              destination.id,
              addCapsuleIds: included
                  .map((item) => item.id)
                  .where((id) => !destination.capsuleIds.contains(id))
                  .toList(),
              mediaSelections: selections,
            );
      if (!mounted) return;
      Navigator.of(context).pushReplacement<void, void>(
        MaterialPageRoute(
          builder: (_) => ShareDetailPage(
            api: widget.api,
            collectionId: result.id,
            initial: result,
            cacheScope: widget.cacheScope,
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _message(error);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.capsule == null ? '分享时间线' : '分享胶囊')),
    body: FutureBuilder(
      future: _choices,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return _ShareLoadError(
            error: snapshot.error!,
            onRetry: () => setState(() {
              _choices = _load();
            }),
          );
        }
        final (collections, pickable, options) = snapshot.data!;
        if (!_initialized) {
          _selected.addAll(pickable.map((item) => item.id));
          _initialized = true;
        }
        final capsule = widget.capsule;
        final containing = capsule == null
            ? <ShareCollection>[]
            : collections.where((item) => item.capsuleIds.contains(capsule.id));
        final destinations = collections
            .where((item) => item.status == ShareStatus.active)
            .toList();
        final alreadyIncluded =
            _destination != null &&
            _selected.isNotEmpty &&
            _destination!.capsuleIds.containsAll(_selected) &&
            !_selected.any(_media.containsKey);
        final supported = pickable.every((item) => item.mediaIds != null);
        final included = pickable.where((item) => _selected.contains(item.id));
        final totalMedia = included.fold(
          0,
          (sum, item) => sum + _selectionFor(item).length,
        );
        final visible = pickable.where((item) {
          if (_selectedOnly && !_selected.contains(item.id)) return false;
          return _matchesCapsule(context, item, _query);
        }).toList();
        return Column(
          children: [
            Expanded(
              child: CustomScrollView(
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                    sliver: SliverMainAxisGroup(
                      slivers: [
                        SliverList.list(
                          children: [
                            if (capsule != null) ...[
                              Card(
                                child: ListTile(
                                  leading: const Icon(
                                    Icons.auto_awesome_outlined,
                                  ),
                                  title: Text(capsule.title),
                                ),
                              ),
                              if (containing.isNotEmpty) ...[
                                _SectionHeading('已加入的合集'),
                                for (final item in containing)
                                  Card(
                                    child: ListTile(
                                      title: Text(item.name),
                                      subtitle: Text(item.status.label),
                                      trailing: const Icon(Icons.chevron_right),
                                      onTap: () async {
                                        await Navigator.of(context).push<void>(
                                          MaterialPageRoute(
                                            builder: (_) => ShareDetailPage(
                                              api: widget.api,
                                              collectionId: item.id,
                                              cacheScope: widget.cacheScope,
                                            ),
                                          ),
                                        );
                                        if (mounted) {
                                          setState(() {
                                            _choices = _load();
                                          });
                                        }
                                      },
                                    ),
                                  ),
                              ],
                            ],
                            if (pickable.isEmpty)
                              const Card(
                                child: ListTile(
                                  title: Text('没有可分享的胶囊'),
                                  subtitle: Text('私密、已归档或没有分享权限的胶囊不可加入。'),
                                ),
                              )
                            else ...[
                              if (!supported)
                                const _InlineError('请先更新实例服务，再选择分享素材。'),
                              if (supported && capsule != null) ...[
                                const _SectionHeading('选择素材'),
                                if (pickable.single.mediaIds!.isNotEmpty)
                                  Row(
                                    children: [
                                      TextButton(
                                        onPressed: _busy
                                            ? null
                                            : () => setState(() {
                                                _media[capsule.id] =
                                                    pickable.single.mediaIds!;
                                              }),
                                        child: const Text('全选'),
                                      ),
                                      TextButton(
                                        onPressed: _busy
                                            ? null
                                            : () => setState(() {
                                                _media[capsule.id] = [];
                                              }),
                                        child: const Text('清空'),
                                      ),
                                    ],
                                  ),
                                ShareMediaGrid(
                                  api: widget.api,
                                  ids: pickable.single.mediaIds!,
                                  selection: _selectionFor(pickable.single)
                                      .toSet(),
                                  cacheScope: widget.cacheScope,
                                  onChanged: _busy
                                      ? null
                                      : (id, checked) => setState(() {
                                          final selected = _selectionFor(
                                            pickable.single,
                                          ).toSet();
                                          if (checked) {
                                            selected.add(id);
                                          } else {
                                            selected.remove(id);
                                          }
                                          _media[capsule.id] = selected
                                              .toList();
                                        }),
                                ),
                              ],
                            ],
                          ],
                        ),
                        if (pickable.isNotEmpty)
                          SliverList.list(
                            children: [
                              const _SectionHeading('保存到'),
                              Card(
                                child: ListTile(
                                  leading: Icon(
                                    _destination == null
                                        ? Icons.add_circle_outline
                                        : Icons.collections_bookmark_outlined,
                                  ),
                                  title: Text(_destination?.name ?? '新建合集'),
                                  subtitle: _destination == null
                                      ? null
                                      : _CollectionSummary(item: _destination!),
                                  trailing: destinations.isEmpty
                                      ? null
                                      : const Icon(Icons.expand_more),
                                  onTap: _busy || destinations.isEmpty
                                      ? null
                                      : () async {
                                          final choice =
                                              await showModalBottomSheet<
                                                String
                                              >(
                                                context: context,
                                                showDragHandle: true,
                                                builder: (sheetContext) => SafeArea(
                                                  child: ListView(
                                                    shrinkWrap: true,
                                                    children: [
                                                      ListTile(
                                                        selected:
                                                            _destination ==
                                                            null,
                                                        title: const Text(
                                                          '新建合集',
                                                        ),
                                                        leading: const Icon(
                                                          Icons
                                                              .add_circle_outline,
                                                        ),
                                                        onTap: () {
                                                          Navigator.of(
                                                            sheetContext,
                                                          ).pop('');
                                                        },
                                                      ),
                                                      const _SectionHeading(
                                                        '加入已有合集',
                                                      ),
                                                      for (final item
                                                          in destinations)
                                                        ListTile(
                                                          selected:
                                                              _destination
                                                                  ?.id ==
                                                              item.id,
                                                          leading: const Icon(
                                                            Icons
                                                                .collections_bookmark_outlined,
                                                          ),
                                                          title: Text(
                                                            item.name,
                                                          ),
                                                          subtitle:
                                                              _CollectionSummary(
                                                                item: item,
                                                              ),
                                                          onTap: () {
                                                            Navigator.of(
                                                              sheetContext,
                                                            ).pop(item.id);
                                                          },
                                                        ),
                                                    ],
                                                  ),
                                                ),
                                              );
                                          if (!mounted || choice == null) {
                                            return;
                                          }
                                          await _changeDestination(
                                            destinations
                                                .where(
                                                  (item) => item.id == choice,
                                                )
                                                .firstOrNull,
                                          );
                                        },
                                ),
                              ),
                              if (_destination == null) ...[
                                const SizedBox(height: 12),
                                TextField(
                                  controller: _name,
                                  enabled: !_busy,
                                  maxLength: 80,
                                  decoration: const InputDecoration(
                                    labelText: '合集名称',
                                  ),
                                ),
                                _ValiditySelector(
                                  days: _days,
                                  allowPermanent: options.permanent,
                                  onChanged: _busy
                                      ? null
                                      : (days) => setState(() => _days = days),
                                ),
                                const SizedBox(height: 8),
                                if (options.generatePassword)
                                  SwitchListTile(
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('生成随机密码'),
                                    subtitle: Text(
                                      _generatePassword
                                          ? '密码随链接发送，访客打开后可直接查看。'
                                          : '持有链接的人无需登录即可查看。',
                                    ),
                                    value: _generatePassword,
                                    onChanged: _busy
                                        ? null
                                        : (value) => setState(
                                            () => _generatePassword = value,
                                          ),
                                  )
                                else
                                  const Text('更新实例服务后，可设置永久有效期和随机密码。'),
                              ] else
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 8,
                                  ),
                                  child: Text(
                                    alreadyIncluded
                                        ? '所选胶囊已在这个合集里。'
                                        : '保存后，原链接会立即显示更新后的内容。',
                                  ),
                                ),
                            ],
                          ),
                        if (capsule == null && pickable.isNotEmpty && supported)
                          SliverList.list(
                            children: [
                              const _SectionHeading('分享内容'),
                              Card(
                                child: ListTile(
                                  leading: const Icon(Icons.checklist),
                                  title: Text(
                                    _selected.length == pickable.length
                                        ? '全部 ${pickable.length} 个胶囊'
                                        : '已选 ${_selected.length} / ${pickable.length} 个胶囊',
                                  ),
                                  subtitle: const Text('可调整胶囊和每个胶囊的素材'),
                                  trailing: Icon(
                                    _customizing
                                        ? Icons.expand_less
                                        : Icons.expand_more,
                                  ),
                                  onTap: _busy
                                      ? null
                                      : () => setState(
                                          () => _customizing = !_customizing,
                                        ),
                                ),
                              ),
                              if (_customizing) ...[
                                const SizedBox(height: 8),
                                TextFormField(
                                  initialValue: _query,
                                  onChanged: (value) => setState(
                                    () => _query = value.trim().toLowerCase(),
                                  ),
                                  decoration: const InputDecoration(
                                    prefixIcon: Icon(Icons.search),
                                    labelText: '搜索胶囊标题或日期',
                                  ),
                                ),
                                Wrap(
                                  spacing: 8,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    FilterChip(
                                      label: const Text('只看已选'),
                                      selected: _selectedOnly,
                                      onSelected: _busy
                                          ? null
                                          : (value) => setState(
                                              () => _selectedOnly = value,
                                            ),
                                    ),
                                    if (!_selectedOnly)
                                      TextButton(
                                        onPressed: _busy || visible.isEmpty
                                            ? null
                                            : () => setState(() {
                                                _selected.addAll(
                                                  visible.map(
                                                    (item) => item.id,
                                                  ),
                                                );
                                              }),
                                        child: Text(
                                          _query.isEmpty ? '全选' : '全选结果',
                                        ),
                                      ),
                                    TextButton(
                                      onPressed:
                                          _busy ||
                                              !visible.any(
                                                (item) =>
                                                    _selected.contains(item.id),
                                              )
                                          ? null
                                          : () => setState(() {
                                              _selected.removeAll(
                                                visible.map((item) => item.id),
                                              );
                                            }),
                                      child: Text(
                                        _query.isEmpty ? '清空选择' : '取消选择结果',
                                      ),
                                    ),
                                  ],
                                ),
                                if (visible.isEmpty)
                                  Padding(
                                    padding: const EdgeInsets.all(12),
                                    child: Text(
                                      _query.isNotEmpty
                                          ? '没有符合条件的胶囊'
                                          : '还没有选中的胶囊',
                                    ),
                                  ),
                              ],
                            ],
                          ),
                        if (capsule == null && supported && _customizing)
                          _CapsuleChoices(
                            items: visible,
                            selected: _selected,
                            selectionFor: _selectionFor,
                            api: widget.api,
                            cacheScope: widget.cacheScope,
                            onPickMedia: _pickMedia,
                            enabled: !_busy,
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
                  ),
                ],
              ),
            ),
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _InlineError(error),
              ),
            if (pickable.isNotEmpty)
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                  child: Row(
                    spacing: 12,
                    children: [
                      Expanded(
                        child: Text('${included.length} 个胶囊 · $totalMedia 项素材'),
                      ),
                      FilledButton.icon(
                        onPressed:
                            _busy ||
                                included.isEmpty ||
                                alreadyIncluded ||
                                !supported
                            ? null
                            : () => _submit(pickable),
                        icon: Icon(
                          _destination == null ? Icons.link : Icons.add,
                        ),
                        label: Text(
                          _busy
                              ? '正在保存…'
                              : _destination == null
                              ? '创建分享链接'
                              : '加入合集',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}

class ShareDetailPage extends StatefulWidget {
  const ShareDetailPage({
    super.key,
    required this.api,
    required this.collectionId,
    this.initial,
    this.cacheScope,
  });

  final ClaraApi api;
  final String collectionId;
  final ShareCollection? initial;
  final String? cacheScope;

  @override
  State<ShareDetailPage> createState() => _ShareDetailPageState();
}

class _ShareDetailPageState extends State<ShareDetailPage> {
  late Future<ShareCollection> _detail = widget.initial == null
      ? widget.api.share(widget.collectionId)
      : Future.value(widget.initial);
  bool _busy = false;
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _report(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _update(Future<ShareCollection> Function() change) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final updated = await change();
      if (mounted) {
        setState(() {
          _detail = Future.value(updated);
        });
      }
    } catch (error) {
      _report(_message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openLink(Uri url) async {
    try {
      await const MethodChannel('clara/sharing').invokeMethod<void>(
        'openGuestLink',
        url
            .replace(queryParameters: {...url.queryParameters, 'preview': '1'})
            .toString(),
      );
    } on PlatformException catch (error) {
      _report(error.message ?? '无法打开浏览器。');
    } on MissingPluginException {
      _report('请复制链接后在浏览器中打开。');
    }
  }

  Future<void> _copyLink(Uri url) async {
    try {
      await Clipboard.setData(ClipboardData(text: url.toString()));
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('分享链接已复制')));
    } on PlatformException catch (error) {
      _report(error.message ?? '复制链接失败。');
    }
  }

  Future<void> _editContents(ShareCollection item) async {
    final updated = await Navigator.of(context).push<ShareCollection>(
      MaterialPageRoute(
        builder: (_) => _ShareContentsPage(
          api: widget.api,
          item: item,
          cacheScope: widget.cacheScope,
        ),
      ),
    );
    if (mounted && updated != null) {
      setState(() {
        _detail = Future.value(updated);
      });
    }
  }

  Future<void> _rename(ShareCollection item) async {
    final name = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _ShareNameDialog(name: item.name),
    );
    if (!mounted || name == null || name == item.name) return;
    await _update(() => widget.api.updateShare(item.id, name: name));
  }

  Future<void> _renew(ShareCollection item) async {
    setState(() => _busy = true);
    final bool permanent;
    try {
      permanent = (await widget.api.shareLinkOptions()).permanent;
    } catch (error) {
      _report(_message(error));
      return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    int days = 30;
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => ClaraFormSheet(
          title: '续期分享链接',
          actionLabel: '续期',
          onSubmit: () => Navigator.pop(context, true),
          child: _ValiditySelector(
            days: days,
            allowPermanent: permanent,
            onChanged: (value) => setSheetState(() => days = value),
          ),
        ),
      ),
    );
    if (!mounted || confirmed != true) return;
    await _update(() => widget.api.renewShare(item.id, expiresInDays: days));
  }

  Future<void> _revoke(ShareCollection item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('撤销分享链接？'),
        content: const Text('撤销后，访客无法再通过原链接访问这些内容。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('撤销链接'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await _update(() => widget.api.revokeShare(item.id));
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _detail,
    builder: (context, snapshot) {
      final item = snapshot.data;
      final canManage = item != null && item.status != ShareStatus.revoked;
      return Scaffold(
        appBar: AppBar(
          title: const Text('分享合集'),
          actions: [
            if (canManage)
              PopupMenuButton<VoidCallback>(
                tooltip: '合集操作',
                enabled: !_busy,
                onSelected: (action) => action(),
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: () => _rename(item),
                    child: const Text('修改合集名称'),
                  ),
                  PopupMenuItem(
                    value: () => Navigator.of(this.context).push<void>(
                      MaterialPageRoute(
                        builder: (_) =>
                            _ShareStatisticsPage(api: widget.api, id: item.id),
                      ),
                    ),
                    child: const Text('访客统计'),
                  ),
                  PopupMenuItem(
                    value: () => _renew(item),
                    child: const Text('续期'),
                  ),
                  PopupMenuItem(
                    value: () => _revoke(item),
                    child: Text(
                      '撤销链接',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ),
        body: snapshot.hasError
            ? _ShareLoadError(
                error: snapshot.error!,
                onRetry: () => setState(() {
                  _detail = widget.api.share(widget.collectionId);
                }),
              )
            : item == null
            ? const Center(child: CircularProgressIndicator())
            : _buildContent(context, item),
      );
    },
  );

  Widget _buildContent(BuildContext context, ShareCollection item) {
    final theme = Theme.of(context);
    final url = item.url;
    final capsules = item.capsules.toList()
      ..sort((a, b) {
        final aDate = a.eventDate;
        final bDate = b.eventDate;
        if (aDate == null) return bDate == null ? a.id.compareTo(b.id) : 1;
        if (bDate == null) return -1;
        final order = bDate.compareTo(aDate);
        return order == 0 ? a.id.compareTo(b.id) : order;
      });
    final entries = [
      for (final capsule in capsules)
        (
          capsule: capsule,
          ids: item.mediaSelections[capsule.id] ?? capsule.mediaIds,
        ),
    ];
    final totalMedia = entries.every((entry) => entry.ids != null)
        ? entries.fold(0, (sum, entry) => sum + entry.ids!.length)
        : null;
    final visible = entries
        .where((entry) => _matchesCapsule(context, entry.capsule, _query))
        .toList();
    String monthOf(DateTime? date) => date == null
        ? '未设日期'
        : MaterialLocalizations.of(context).formatMonthYear(date);
    return CustomScrollView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          sliver: SliverMainAxisGroup(
            slivers: [
              SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 5,
                        children: [
                          Text(item.name, style: theme.textTheme.headlineSmall),
                          Text(
                            [
                              item.status.label,
                              if (item.sourceTimelineNames.length == 1)
                                item.sourceTimelineNames.single,
                              if (item.expiresAt case final date?)
                                '${_date(context, date)} 到期'
                              else
                                '永久有效',
                            ].join(' · '),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          if (item.status == ShareStatus.active) ...[
                            if (item.originScope == 'lan')
                              const Text('仅局域网可访问。')
                            else if (item.originScope == 'unconfigured')
                              const Text('可在实例设置中配置外网分享地址。'),
                            if (item.hasLink && url != null)
                              Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                children: [
                                  FilledButton.tonalIcon(
                                    onPressed: _busy
                                        ? null
                                        : () => _copyLink(url),
                                    icon: const Icon(
                                      Icons.copy_outlined,
                                      size: 18,
                                    ),
                                    label: const Text('复制链接'),
                                  ),
                                  TextButton.icon(
                                    onPressed: _busy
                                        ? null
                                        : () => _openLink(url),
                                    icon: const Icon(
                                      Icons.open_in_new,
                                      size: 18,
                                    ),
                                    label: const Text('预览访客页'),
                                  ),
                                ],
                              ),
                          ],
                        ],
                      ),
                    ),
                    if (_busy) const LinearProgressIndicator(),
                    const Divider(height: 1),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 8, 0, 8),
                      child: Wrap(
                        spacing: 8,
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('分享内容', style: theme.textTheme.titleMedium),
                              Text(
                                [
                                  '${item.capsuleCount} 个胶囊',
                                  if (totalMedia != null) '$totalMedia 项素材',
                                ].join(' · '),
                              ),
                            ],
                          ),
                          if (item.status != ShareStatus.revoked)
                            TextButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => _editContents(item),
                              icon: const Icon(Icons.edit_outlined, size: 18),
                              label: const Text('编辑分享内容'),
                            ),
                        ],
                      ),
                    ),
                    if (entries.length > 1)
                      _CapsuleSearchField(
                        controller: _search,
                        onChanged: (value) => setState(() => _query = value),
                      ),
                    if (entries.isEmpty)
                      const ListTile(title: Text('暂无可见胶囊'))
                    else if (visible.isEmpty)
                      const ListTile(title: Text('没有符合条件的胶囊'))
                    else if (_query.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
                        child: Text('找到 ${visible.length} 个胶囊'),
                      ),
                  ],
                ),
              ),
              SliverList.builder(
                itemCount: visible.length,
                itemBuilder: (context, index) {
                  final (:capsule, :ids) = visible[index];
                  final date = capsule.eventDate;
                  final month = monthOf(date);
                  final firstInMonth =
                      index == 0 ||
                      month != monthOf(visible[index - 1].capsule.eventDate);
                  return Column(
                    key: ValueKey(capsule.id),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (firstInMonth)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 14, 4, 4),
                          child: Text(
                            month,
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      Card(
                        margin: const EdgeInsets.only(bottom: 6),
                        clipBehavior: Clip.antiAlias,
                        child: ListTile(
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          leading: switch (ids?.firstOrNull) {
                            final String mediaId => ShareMediaCover(
                              key: ValueKey(mediaId),
                              api: widget.api,
                              cacheScope: widget.cacheScope,
                              mediaId: mediaId,
                              size: 52,
                            ),
                            _ => Container(
                              width: 52,
                              height: 52,
                              decoration: BoxDecoration(
                                color:
                                    theme.colorScheme.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(Icons.notes_outlined, size: 22),
                            ),
                          },
                          title: Text(
                            capsule.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            [
                              if (date != null) _date(context, date),
                              if (item.sourceTimelineNames.length > 1)
                                capsule.timelineName,
                              if (ids != null)
                                ids.isEmpty ? '仅文字和地点' : '${ids.length} 项素材',
                            ].join(' · '),
                          ),
                          trailing: const Icon(Icons.chevron_right, size: 20),
                          onTap: () => Navigator.of(context).push<void>(
                            MaterialPageRoute(
                              builder: (_) => _SharedCapsulePage(
                                api: widget.api,
                                capsule: capsule,
                                mediaIds: ids,
                                cacheScope: widget.cacheScope,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SharedCapsulePage extends StatefulWidget {
  const _SharedCapsulePage({
    required this.api,
    required this.capsule,
    required this.mediaIds,
    required this.cacheScope,
  });

  final ClaraApi api;
  final ShareCapsule capsule;
  final List<String>? mediaIds;
  final String? cacheScope;

  @override
  State<_SharedCapsulePage> createState() => _SharedCapsulePageState();
}

class _SharedCapsulePageState extends State<_SharedCapsulePage> {
  late Future<CapsuleItem> _content = widget.api.capsule(widget.capsule.id);

  @override
  Widget build(BuildContext context) {
    final capsule = widget.capsule;
    final ids = widget.mediaIds;
    return Scaffold(
      appBar: AppBar(title: const Text('已分享胶囊')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
        children: [
          Text(capsule.title, style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: 6),
          Text(
            [
              capsule.timelineName,
              if (capsule.eventDate case final date?) _date(context, date),
            ].join(' · '),
          ),
          const SizedBox(height: 16),
          FutureBuilder(
            future: _content,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => setState(() {
                      _content = widget.api.capsule(capsule.id);
                    }),
                    icon: const Icon(Icons.refresh),
                    label: const Text('正文加载失败，点击重试'),
                  ),
                );
              }
              final content = snapshot.data;
              if (content == null) return const LinearProgressIndicator();
              final location = content.location?.label ?? '';
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 12,
                children: [
                  if (content.body.trim().isNotEmpty)
                    SelectableText(content.body),
                  if (location.isNotEmpty) Text('地点 · $location'),
                  if (content.body.trim().isEmpty &&
                      location.isEmpty &&
                      ids?.isEmpty == true)
                    const Text('此胶囊暂无正文、地点或素材。'),
                ],
              );
            },
          ),
          if (ids == null)
            const Text('此实例未提供素材清单，可在访客页查看。')
          else if (ids.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              '已分享素材 · ${ids.length} 项',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            CapsuleGallery(
              api: widget.api,
              mediaIds: ids,
              cacheScope: widget.cacheScope,
            ),
          ],
        ],
      ),
    );
  }
}

class _ShareContentsPage extends StatefulWidget {
  const _ShareContentsPage({
    required this.api,
    required this.item,
    required this.cacheScope,
  });
  final ClaraApi api;
  final ShareCollection item;
  final String? cacheScope;

  @override
  State<_ShareContentsPage> createState() => _ShareContentsPageState();
}

class _ShareContentsPageState extends State<_ShareContentsPage> {
  late Future<List<ShareCapsule>> _eligible = widget.api
      .eligibleShareCapsules();
  late final _selected = widget.item.capsuleIds.toSet();
  final _media = <String, List<String>>{};
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<String> _selectionFor(ShareCapsule item) => _availableSelection(
    item,
    _media[item.id] ?? widget.item.mediaSelections[item.id],
  );

  Future<void> _pickMedia(ShareCapsule item) async {
    final chosen = await _showMediaPicker(
      context,
      widget.api,
      widget.cacheScope,
      item,
      _selectionFor(item),
    );
    if (mounted && chosen != null) setState(() => _media[item.id] = chosen);
  }

  bool _busy = false;
  String? _error;

  Future<void> _save(Map<String, ShareCapsule> eligible) async {
    final original = widget.item.capsuleIds;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final updated = await widget.api.updateShare(
        widget.item.id,
        addCapsuleIds: _selected.difference(original).toList(),
        removeCapsuleIds: original.difference(_selected).toList(),
        mediaSelections: {
          for (final id in _selected)
            if (eligible[id] case final item?)
              if (!original.contains(id) || _media.containsKey(id))
                id: _selectionFor(item),
        },
      );
      if (mounted) Navigator.of(context).pop(updated);
    } catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _message(error);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('编辑分享内容')),
    body: FutureBuilder(
      future: _eligible,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return _ShareLoadError(
            error: snapshot.error!,
            onRetry: () => setState(() {
              _eligible = widget.api.eligibleShareCapsules();
            }),
          );
        }
        final eligible = {for (final item in snapshot.data!) item.id: item};
        final original = widget.item.capsuleIds;
        final changed =
            _selected.length != original.length ||
            !original.containsAll(_selected) ||
            _selected.any(_media.containsKey);
        final supported = eligible.values.every(
          (item) => item.mediaIds != null,
        );
        final visible = [
          ...eligible.values,
          ...widget.item.capsules.where(
            (item) => !eligible.containsKey(item.id),
          ),
        ].where((item) => _matchesCapsule(context, item, _query)).toList();
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: _CapsuleSearchField(
                controller: _search,
                onChanged: (value) => setState(() => _query = value),
              ),
            ),
            Expanded(
              child: CustomScrollView(
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    sliver: SliverMainAxisGroup(
                      slivers: [
                        SliverToBoxAdapter(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('可从多条时间线选择。保存后，原链接中的内容会立即更新。'),
                              if (!supported)
                                const _InlineError('请先更新实例服务，再编辑分享素材。'),
                              if (visible.isEmpty)
                                const ListTile(title: Text('没有符合条件的胶囊')),
                            ],
                          ),
                        ),
                        _CapsuleChoices(
                          items: visible,
                          selected: _selected,
                          selectionFor: _selectionFor,
                          api: widget.api,
                          cacheScope: widget.cacheScope,
                          onPickMedia: (item) async {
                            if (eligible.containsKey(item.id)) {
                              await _pickMedia(item);
                            }
                          },
                          enabled: !_busy && supported,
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
                  ),
                ],
              ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _selected.isEmpty && changed
                          ? '保存后，访客将看不到该合集中的任何胶囊。'
                          : '已选 ${_selected.length} 个胶囊',
                    ),
                    if (_error case final error?) _InlineError(error),
                    FilledButton(
                      onPressed: _busy || !changed || !supported
                          ? null
                          : () => _save(eligible),
                      child: Text(_busy ? '正在保存…' : '保存分享内容'),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}

class _ShareNameDialog extends StatefulWidget {
  const _ShareNameDialog({required this.name});
  final String name;

  @override
  State<_ShareNameDialog> createState() => _ShareNameDialogState();
}

class _ShareNameDialogState extends State<_ShareNameDialog> {
  late final _name = TextEditingController(text: widget.name);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final name = _name.text.trim();
    return ClaraFormSheet(
      title: '修改合集名称',
      actionLabel: '保存名称',
      onSubmit: name.isEmpty || name.runes.length > 80
          ? null
          : () => Navigator.pop(context, name),
      child: TextField(
        autofocus: true,
        controller: _name,
        maxLength: 80,
        decoration: const InputDecoration(labelText: '合集名称'),
        onChanged: (_) => setState(() {}),
      ),
    );
  }
}

class _ShareStatisticsPage extends StatefulWidget {
  const _ShareStatisticsPage({required this.api, required this.id});
  final ClaraApi api;
  final String id;

  @override
  State<_ShareStatisticsPage> createState() => _ShareStatisticsPageState();
}

class _ShareStatisticsPageState extends State<_ShareStatisticsPage>
    with WidgetsBindingObserver {
  late Future<Map<String, dynamic>> _statistics = widget.api.shareStatistics(
    widget.id,
  );
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && !_busy) {
      _refreshStatistics();
    }
  }

  void _refreshStatistics() {
    final statistics = widget.api.shareStatistics(widget.id);
    setState(() {
      _statistics = statistics;
    });
  }

  Future<void> _toggle(bool enabled) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.setShareStatistics(widget.id, enabled);
      if (mounted) _refreshStatistics();
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('访客统计'),
      actions: [
        IconButton(
          tooltip: '刷新',
          onPressed: _busy ? null : _refreshStatistics,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: FutureBuilder(
      future: _statistics,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return _ShareLoadError(
            error: snapshot.error!,
            onRetry: _refreshStatistics,
          );
        }
        final stats = snapshot.data!;
        final lastVisit = stats['lastVisitAt'] as num?;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: [
            Card(
              child: ListTile(
                title: Text(
                  '累计 ${stats['total'] ?? 0} 次访问 · ${stats['uniqueVisitors'] ?? 0} 位访客',
                ),
                subtitle: Text(
                  '近 ${stats['rangeDays'] ?? 30} 天 ${stats['periodTotal'] ?? 0} 次访问 · ${stats['periodUniqueVisitors'] ?? 0} 位访客'
                  '\n最近访问：${lastVisit == null ? '暂无' : _date(context, DateTime.fromMillisecondsSinceEpoch(lastVisit.toInt()))}',
                ),
              ),
            ),
            Card(
              child: ListTile(
                leading: const Icon(Icons.favorite_border),
                title: const Text('访客点赞'),
                trailing: Text('${stats['likes'] ?? 0} 个'),
              ),
            ),
            if (stats['legacyViewsWithoutVisitor'] == true)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text('访客人数从启用去重统计时开始计算。'),
              ),
            Card(
              child: SwitchListTile(
                title: const Text('统计此链接的访问和访客'),
                subtitle: Text('保留 ${stats['retentionDays'] ?? 90} 天。'),
                value: stats['enabled'] == true,
                onChanged: _busy ? null : _toggle,
              ),
            ),
            if (_error case final error?) _InlineError(error),
            for (final day
                in (stats['days'] as List? ?? const []).whereType<Map>())
              ListTile(
                dense: true,
                title: Text('${day['day']}'),
                trailing: Text(
                  '${day['views']} 次 · ${day['uniqueVisitors'] ?? 0} 人',
                ),
              ),
          ],
        );
      },
    ),
  );
}

class _CapsuleChoices extends StatelessWidget {
  const _CapsuleChoices({
    required this.items,
    required this.selected,
    required this.enabled,
    required this.onChanged,
    required this.selectionFor,
    required this.onPickMedia,
    required this.api,
    required this.cacheScope,
  });

  final List<ShareCapsule> items;
  final Set<String> selected;
  final bool enabled;
  final void Function(String id, bool checked) onChanged;
  final List<String> Function(ShareCapsule) selectionFor;
  final ValueChanged<ShareCapsule> onPickMedia;
  final ClaraApi api;
  final String? cacheScope;

  @override
  Widget build(BuildContext context) {
    final grouped = [
      for (final group in _capsulesByTimeline(items).values)
        for (final (index, capsule) in group.indexed) (capsule, index == 0),
    ];
    return SliverList.builder(
      itemCount: grouped.length,
      itemBuilder: (context, index) {
        final (capsule, firstInTimeline) = grouped[index];
        return Column(
          key: ValueKey(capsule.id),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (firstInTimeline)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
                child: Text(
                  capsule.timelineName,
                  style: Theme.of(context).textTheme.labelLarge,
                ),
              ),
            Card(
              child: Row(
                children: [
                  Expanded(
                    child: CheckboxListTile(
                      value: selected.contains(capsule.id),
                      title: Text(capsule.title),
                      secondary: switch (capsule.mediaIds?.firstOrNull) {
                        final String mediaId => ShareMediaCover(
                          key: ValueKey(mediaId),
                          api: api,
                          cacheScope: cacheScope,
                          mediaId: mediaId,
                        ),
                        _ => null,
                      },
                      subtitle: capsule.eventDate == null
                          ? null
                          : Text(_date(context, capsule.eventDate!)),
                      controlAffinity: ListTileControlAffinity.leading,
                      onChanged: enabled
                          ? (checked) => onChanged(capsule.id, checked ?? false)
                          : null,
                    ),
                  ),
                  if (selected.contains(capsule.id) &&
                      (capsule.mediaIds?.isNotEmpty ?? false))
                    Padding(
                      padding: const EdgeInsets.only(right: 5),
                      child: TextButton(
                        onPressed: enabled ? () => onPickMedia(capsule) : null,
                        child: Text(
                          '素材 ${selectionFor(capsule).length}/${capsule.mediaIds!.length}',
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _CollectionSummary extends StatelessWidget {
  const _CollectionSummary({required this.item});
  final ShareCollection item;

  @override
  Widget build(BuildContext context) => Text(
    [
      [
        '${item.capsuleCount} 个胶囊',
        if (item.expiresAt case final date?)
          '${_date(context, date)} 到期'
        else
          '永久有效',
      ].join(' · '),
      if (item.sourceTimelineNames.isNotEmpty)
        item.sourceTimelineNames.join('、'),
    ].join('\n'),
  );
}

class _ValiditySelector extends StatelessWidget {
  const _ValiditySelector({
    required this.days,
    required this.allowPermanent,
    this.onChanged,
  });
  final int days;
  final bool allowPermanent;
  final ValueChanged<int>? onChanged;

  @override
  Widget build(BuildContext context) => DropdownButtonFormField<int>(
    initialValue: days,
    decoration: const InputDecoration(labelText: '链接有效期'),
    items: [
      for (final days in _validityDays)
        if (allowPermanent || days != 0)
          DropdownMenuItem(
            value: days,
            child: Text(days == 0 ? '永久' : '$days 天'),
          ),
    ],
    onChanged: onChanged == null ? null : (days) => onChanged!(days!),
  );
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading(this.label);
  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
    child: Text(label, style: Theme.of(context).textTheme.titleMedium),
  );
}

class _InlineError extends StatelessWidget {
  const _InlineError(this.message);
  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Semantics(
      liveRegion: true,
      child: Text(
        message,
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
    ),
  );
}

class _ShareLoadError extends StatelessWidget {
  const _ShareLoadError({required this.error, required this.onRetry});
  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _InlineError(_message(error)),
          TextButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    ),
  );
}

Map<String, List<ShareCapsule>> _capsulesByTimeline(List<ShareCapsule> items) {
  final grouped = <String, List<ShareCapsule>>{};
  for (final item in items) {
    (grouped[item.timelineId] ??= []).add(item);
  }
  return grouped;
}

class _CapsuleSearchField extends StatelessWidget {
  const _CapsuleSearchField({
    required this.controller,
    required this.onChanged,
  });

  final TextEditingController controller;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    onChanged: (value) => onChanged(value.trim().toLowerCase()),
    textInputAction: TextInputAction.search,
    decoration: InputDecoration(
      labelText: '按标题、日期或时间线搜索',
      prefixIcon: const Icon(Icons.search),
      suffixIcon: controller.text.isEmpty
          ? null
          : IconButton(
              onPressed: () {
                controller.clear();
                onChanged('');
              },
              tooltip: '清除搜索',
              icon: const Icon(Icons.close),
            ),
      border: const OutlineInputBorder(),
      isDense: true,
    ),
  );
}

bool _matchesCapsule(BuildContext context, ShareCapsule capsule, String query) {
  if (query.isEmpty) return true;
  final date = capsule.eventDate;
  return [
    capsule.title,
    capsule.timelineName,
    if (date != null) ...[
      _date(context, date),
      date.toIso8601String().split('T').first,
      MaterialLocalizations.of(context).formatMonthYear(date),
    ],
  ].any((value) => value.toLowerCase().contains(query));
}

String _message(Object error) {
  final cause = switch (error) {
    ParallelWaitError(:final errors)
        when errors is (AsyncError?, AsyncError?) =>
      errors.$1?.error ?? errors.$2?.error ?? error,
    _ => error,
  };
  return cause is HttpException ? cause.message : '连接失败，请检查实例地址和网络。';
}

String _date(BuildContext context, DateTime date) =>
    MaterialLocalizations.of(context).formatCompactDate(date);

List<String> _availableSelection(ShareCapsule item, List<String>? saved) {
  final ids = item.mediaIds ?? const <String>[];
  if (saved == null) return ids;
  final set = saved.toSet();
  return ids.where(set.contains).toList();
}

Future<List<String>?> _showMediaPicker(
  BuildContext context,
  ClaraApi api,
  String? cacheScope,
  ShareCapsule item,
  List<String> selection,
) => Navigator.of(context).push<List<String>>(
  MaterialPageRoute(
    builder: (_) => ShareMediaPicker(
      api: api,
      capsule: item,
      selection: selection,
      cacheScope: cacheScope,
    ),
  ),
);
