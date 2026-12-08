import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';

import 'account_profile.dart';
import 'api.dart';
import 'cached_avatar.dart';
import 'media_gallery.dart';

class CapsuleComments extends StatefulWidget {
  const CapsuleComments({
    required this.api,
    required this.capsuleId,
    required this.anchor,
    required this.onPosted,
    this.capsule,
    this.membersLoader,
    this.currentUser,
    super.key,
  });

  final ClaraApi api;
  final String capsuleId;
  final GlobalKey anchor;
  final VoidCallback onPosted;
  final ValueListenable<CapsuleItem>? capsule;
  final Map<String, dynamic>? currentUser;

  /// Loads members allowed to be mentioned in this capsule's timeline.
  final Future<List<Map<String, dynamic>>> Function()? membersLoader;

  @override
  State<CapsuleComments> createState() => CapsuleCommentsState();
}

class CapsuleCommentsState extends State<CapsuleComments> {
  late Future<List<Map<String, dynamic>>> _comments = _loadComments();
  final Set<String> _expanded = {};
  bool _composing = false;
  bool _deleting = false;

  Future<List<Map<String, dynamic>>> _loadComments() => widget.api
      .comments(widget.capsuleId)
      .timeout(const Duration(seconds: 15));

  Future<void> compose() => _compose();

  Future<void> composeReply(Map<String, dynamic> comment) async {
    final entries = await _comments.catchError(
      (Object _) => <Map<String, dynamic>>[],
    );
    if (!mounted) return;
    final entry = entries
        .where((item) => item['id'] == comment['id'])
        .firstOrNull;
    await _compose(
      replyTo: entry ?? comment,
      threadId: (entry?['parentId'] as String?)?.isNotEmpty == true
          ? entry!['parentId'] as String
          : comment['id'] as String,
    );
  }

  Future<void> _deleteComment(String commentId) async {
    if (_deleting) return;
    _deleting = true;
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('删除这条评论？'),
          content: const Text('删除后无法恢复，已有回复会保留。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      try {
        await widget.api
            .deleteComment(widget.capsuleId, commentId)
            .timeout(const Duration(seconds: 15));
      } on ClaraApiException catch (error) {
        if (!mounted) return;
        if (error.statusCode != 404) rethrow;
      }
      if (!mounted) return;
      setState(() {
        _expanded.remove(commentId);
        _comments = _loadComments();
      });
      widget.onPosted();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('删除评论失败，请重试')));
      }
    } finally {
      _deleting = false;
    }
  }

  Future<void> _compose({
    Map<String, dynamic>? replyTo,
    String? threadId,
  }) async {
    if (_composing) return;
    _composing = true;
    try {
      final posted = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        isDismissible: false,
        enableDrag: false,
        builder: (context) => _CommentComposer(
          api: widget.api,
          capsuleId: widget.capsuleId,
          replyTo: replyTo,
          membersLoader: widget.membersLoader,
        ),
      );
      if (!mounted || posted != true) return;
      setState(() {
        if (threadId != null) _expanded.add(threadId);
        _comments = _loadComments();
      });
      widget.onPosted();
    } finally {
      _composing = false;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _comments,
    builder: (context, snapshot) {
      final entries = snapshot.data ?? const <Map<String, dynamic>>[];
      final capsule = widget.capsule;
      final theme = Theme.of(context);

      Widget title(int count) => Text(
        '共 ${max(count, entries.length)} 条评论',
        style: theme.textTheme.titleMedium,
      );

      return SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              key: widget.anchor,
              padding: const EdgeInsets.fromLTRB(4, 12, 4, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  capsule == null
                      ? title(entries.length)
                      : ValueListenableBuilder<CapsuleItem>(
                          valueListenable: capsule,
                          builder: (_, item, _) => title(item.comments),
                        ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: compose,
                      icon: widget.currentUser != null
                          ? AccountAvatar(
                              api: widget.api,
                              user: widget.currentUser!,
                              radius: 13,
                            )
                          : const Icon(Icons.edit_outlined, size: 17),
                      label: const Text('写下你的回应'),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (snapshot.hasError)
            SliverToBoxAdapter(
              child: ListTile(
                title: const Text('加载评论失败'),
                trailing: TextButton(
                  onPressed: () => setState(() => _comments = _loadComments()),
                  child: const Text('重试'),
                ),
              ),
            )
          else if (entries.isEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: snapshot.connectionState != ConnectionState.done
                    ? const Center(child: CircularProgressIndicator())
                    : const Text('还没有评论'),
              ),
            )
          else
            _threads(entries),
        ],
      );
    },
  );

  Widget _threads(List<Map<String, dynamic>> entries) {
    final byId = {for (final entry in entries) '${entry['id']}': entry};
    final threads = <String, List<Map<String, dynamic>>>{};
    for (final entry in entries) {
      var root = entry;
      final visited = <String>{};
      for (
        var parent = byId[root['parentId']];
        parent != null;
        parent = byId[root['parentId']]
      ) {
        if (!visited.add('${root['id']}')) {
          root = entry;
          break;
        }
        root = parent;
      }
      final rootId = '${root['id']}';
      final thread = threads.putIfAbsent(rootId, () => [root]);
      if (entry != root) thread.add(entry);
    }

    final groups = threads.entries.toList();
    return SliverList.builder(
      itemCount: groups.length,
      itemBuilder: (context, index) {
        final group = groups[index];
        final replies = group.value.skip(1);
        final expanded = _expanded.contains(group.key);
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _comment(group.value.first, group.key),
              for (final reply in expanded ? replies : replies.take(1))
                Padding(
                  padding: const EdgeInsets.only(left: 34, top: 4),
                  child: _comment(
                    reply,
                    group.key,
                    parent: reply['parentId'] == group.key
                        ? null
                        : byId[reply['parentId']],
                  ),
                ),
              if (replies.length > 1)
                Padding(
                  padding: const EdgeInsets.only(left: 66),
                  child: TextButton(
                    onPressed: () => setState(() {
                      if (expanded) {
                        _expanded.remove(group.key);
                      } else {
                        _expanded.add(group.key);
                      }
                    }),
                    child: Text(
                      expanded ? '收起回复' : '展开 ${replies.length - 1} 条回复',
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _comment(
    Map<String, dynamic> entry,
    String threadId, {
    Map<String, dynamic>? parent,
  }) {
    final name = '${entry['userName'] ?? '成员'}'.trim();
    final userId = entry['userId'];
    final self = userId is String && userId == widget.currentUser?['id'];
    final ownAvatarVersion = widget.currentUser?['avatarVersion'];
    final avatarVersion =
        entry['avatarVersion'] ?? (self ? ownAvatarVersion : null);
    final avatarUrl =
        userId is String && avatarVersion is String && avatarVersion.isNotEmpty
        ? self
              ? widget.api.avatarUrl(userId, avatarVersion)
              : '${widget.api.baseUrl}/capsules/${Uri.encodeComponent(widget.capsuleId)}'
                    '/comment-avatars/${Uri.encodeComponent(userId)}?v=${Uri.encodeQueryComponent(avatarVersion)}'
        : null;
    final placeholder = Text(name.isEmpty ? '人' : name.characters.first);
    final body = '${entry['body'] ?? ''}';
    final timestamp = entry['createdAt'];
    final stickerId = '${entry['stickerId'] ?? ''}';
    final stickerVersion = (entry['stickerVersion'] as num?)?.toInt() ?? 1;
    final stickerLabel = '${entry['stickerAlt'] ?? '贴纸'}';
    final mediaIds =
        (entry['mediaIds'] as List?)?.whereType<String>().toList() ??
        const <String>[];
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CircleAvatar(
          radius: 15,
          backgroundColor: theme.colorScheme.secondaryContainer,
          foregroundColor: theme.colorScheme.onSecondaryContainer,
          child: avatarUrl == null
              ? placeholder
              : ClipOval(
                  child: CachedAvatarImage(
                    api: widget.api,
                    url: avatarUrl,
                    size: 30,
                    cacheWidth: 90,
                    errorBuilder: (_, _, _) => placeholder,
                  ),
                ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name.isEmpty ? '成员' : name,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (parent != null)
                Text(
                  '回复 @${parent['userName'] ?? '成员'}',
                  style: theme.textTheme.labelSmall,
                ),
              if (body.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(body, style: theme.textTheme.bodyMedium),
                ),
              if (stickerId.isNotEmpty)
                _CommentPreviewButton(
                  label: '查看表情：$stickerLabel',
                  onTap: () => _showCommentImages(context, widget.api, [
                    GalleryAsset(
                      id: widget.api
                          .stickerImage(stickerId, stickerVersion)
                          .toString(),
                      name: stickerLabel,
                      kind: 'image',
                    ),
                  ]),
                  child: _CommentSticker(
                    api: widget.api,
                    id: stickerId,
                    version: stickerVersion,
                    label: stickerLabel,
                    size: 72,
                  ),
                ),
              if (mediaIds.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 7),
                  child: _CommentMedia(
                    api: widget.api,
                    ids: mediaIds,
                    onPreview: (index) =>
                        _showCommentImages(context, widget.api, [
                          for (final (index, id) in mediaIds.indexed)
                            GalleryAsset(
                              id: widget.api.mediaImage(id).toString(),
                              name: '评论照片 ${index + 1}',
                              kind: 'image',
                            ),
                        ], initial: index),
                  ),
                ),
              Row(
                children: [
                  if (timestamp is num && timestamp > 0) ...[
                    Text(
                      _commentTime(context, timestamp.toInt()),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  TextButton(
                    onPressed: () =>
                        _compose(replyTo: entry, threadId: threadId),
                    child: const Text('回复'),
                  ),
                  if (entry['canDelete'] == true) ...[
                    const Spacer(),
                    PopupMenuButton<String>(
                      tooltip: '评论操作',
                      icon: const Icon(Icons.more_horiz, size: 18),
                      onSelected: (_) => _deleteComment('${entry['id']}'),
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: 'delete',
                          child: Text(
                            '删除评论',
                            style: TextStyle(color: theme.colorScheme.error),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

String _commentTime(BuildContext context, int epoch) {
  final date = DateTime.fromMillisecondsSinceEpoch(epoch);
  final age = DateTime.now().difference(date);
  if (age.inMinutes < 1) return '刚刚';
  if (age.inHours < 1) return '${age.inMinutes} 分钟前';
  if (age.inDays < 1) return '${age.inHours} 小时前';
  if (age.inDays < 7) return '${age.inDays} 天前';
  return MaterialLocalizations.of(context).formatCompactDate(date);
}

class _CommentComposer extends StatefulWidget {
  const _CommentComposer({
    required this.api,
    required this.capsuleId,
    required this.replyTo,
    required this.membersLoader,
  });

  final ClaraApi api;
  final String capsuleId;
  final Map<String, dynamic>? replyTo;
  final Future<List<Map<String, dynamic>>> Function()? membersLoader;

  @override
  State<_CommentComposer> createState() => _CommentComposerState();
}

class _CommentComposerState extends State<_CommentComposer> {
  final _draft = TextEditingController();
  final _focus = FocusNode();
  bool _sending = false;
  String? _stickerCollection;
  bool _showStickers = false;
  Future<StickerFeed>? _stickers;
  Map<String, dynamic>? _selectedSticker;
  String? _error;
  final Map<String, String> _mentions = {};
  final List<String> _mediaIds = [];
  bool _uploadingImage = false;
  bool _choosingMention = false;
  static const _imageLimit = 9;
  static const _recentCollection = '';

  @override
  void dispose() {
    _draft.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _draft.text.trim();
    final sticker = _selectedSticker;
    if (_sending ||
        _uploadingImage ||
        _choosingMention ||
        (text.isEmpty && sticker == null && _mediaIds.isEmpty)) {
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    final parentId = widget.replyTo?['id'] as String?;
    final mentionIds = _mentions.entries
        .where(
          (entry) => RegExp(
            '(?:^|\\s)@${RegExp.escape(entry.value)}'
            r'(?=$|[\s，。！？、,.!?])',
          ).hasMatch(text),
        )
        .map((entry) => entry.key)
        .toList();
    try {
      if (sticker == null) {
        await widget.api.comment(
          widget.capsuleId,
          text,
          parentId: parentId,
          mentionIds: mentionIds,
          mediaIds: _mediaIds,
        );
      } else {
        await widget.api.commentSticker(
          widget.capsuleId,
          sticker,
          parentId: parentId,
          body: text,
          mentionIds: mentionIds,
          mediaIds: _mediaIds,
        );
      }
      if (mounted) Navigator.of(context).pop(true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error is ClaraApiException ? error.message : '发送失败，请重试';
        _sending = false;
      });
    }
  }

  void _toggleStickers() {
    if (!_showStickers) _focus.unfocus();
    setState(() {
      _showStickers = !_showStickers;
      if (_showStickers) _stickers = widget.api.stickerFeed();
    });
  }

  Future<void> _pickImages() async {
    if (_uploadingImage || _sending) return;
    final capacity = _imageLimit - _mediaIds.length;
    if (capacity <= 0) {
      setState(() => _error = '每条评论最多添加 9 张图片');
      return;
    }
    setState(() {
      _uploadingImage = true;
      _error = null;
    });
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: true,
        withData: false,
      );
      if (!mounted || result == null) return;
      final paths = result.files
          .map((file) => file.path)
          .whereType<String>()
          .where((path) => path.isNotEmpty)
          .toList();
      if (paths.length > capacity) {
        setState(() => _error = '每条评论最多添加 9 张图片，已保留前 $capacity 张');
      }
      if (paths.length < result.files.length && paths.length <= capacity) {
        setState(() => _error = '有图片无法从设备读取');
      }
      for (final path in paths.take(capacity)) {
        final id = await widget.api.uploadFile(path);
        if (!mounted) return;
        setState(() => _mediaIds.add(id));
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is ClaraApiException ? error.message : '图片上传失败，请重试';
        });
      }
    } finally {
      if (mounted) setState(() => _uploadingImage = false);
    }
  }

  void _textChanged(String text) {
    setState(() {});
    final offset = _draft.selection.baseOffset;
    if (widget.membersLoader != null &&
        offset > 0 &&
        _draft.selection.isCollapsed &&
        offset <= text.length &&
        text[offset - 1] == '@' &&
        (offset == 1 || text[offset - 2].trim().isEmpty)) {
      unawaited(_pickMention(replaceAt: offset - 1));
    }
  }

  Future<void> _pickMention({int? replaceAt}) async {
    final loader = widget.membersLoader;
    if (loader == null || _choosingMention || _sending || _uploadingImage) {
      return;
    }
    setState(() => _choosingMention = true);
    try {
      final members = await loader().timeout(const Duration(seconds: 12));
      if (!mounted) return;
      final selected = await showModalBottomSheet<Map<String, dynamic>>(
        context: context,
        showDragHandle: true,
        useSafeArea: true,
        builder: (context) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              const ListTile(title: Text('提及时间线成员')),
              if (members.isEmpty) const ListTile(title: Text('暂无其他成员')),
              for (final member in members)
                ListTile(
                  leading: const CircleAvatar(
                    child: Icon(Icons.person_outline),
                  ),
                  title: Text('${member['name'] ?? '成员'}'),
                  onTap: () => Navigator.pop(context, member),
                ),
            ],
          ),
        ),
      );
      if (!mounted || selected == null) return;
      final id = '${selected['id'] ?? ''}';
      final name = '${selected['name'] ?? '成员'}';
      if (id.isEmpty) return;
      final text = _draft.text;
      final selection = _draft.selection;
      final selectAt =
          replaceAt != null &&
          replaceAt < text.length &&
          text[replaceAt] == '@';
      final start = selectAt
          ? replaceAt
          : selection.isValid
          ? selection.start
          : text.length;
      final end = selectAt
          ? start + 1
          : selection.isValid
          ? selection.end
          : text.length;
      final separator = start == 0 || text[start - 1].trim().isEmpty ? '' : ' ';
      final mention = '$separator@$name ';
      final updated = text.replaceRange(start, end, mention);
      if (updated.characters.length > 1000) {
        setState(() => _error = '评论最多 1000 字');
        return;
      }
      if (_mentions.length >= 30 && !_mentions.containsKey(id)) {
        setState(() => _error = '每条评论最多提及 30 位成员');
        return;
      }
      setState(() {
        _mentions[id] = name;
        _error = null;
        _draft.value = TextEditingValue(
          text: updated,
          selection: TextSelection.collapsed(offset: start + mention.length),
        );
      });
      _focus.requestFocus();
    } catch (_) {
      if (mounted) setState(() => _error = '成员加载失败，请重试');
    } finally {
      if (mounted) setState(() => _choosingMention = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final reply = widget.replyTo;
    final title = reply == null ? '写评论' : '回复 @${reply['userName'] ?? '成员'}';
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_sending && !_uploadingImage,
      child: AnimatedPadding(
        duration: const Duration(milliseconds: 160),
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(title, style: theme.textTheme.titleMedium),
                    ),
                    IconButton(
                      tooltip: '关闭评论输入',
                      onPressed: _sending || _uploadingImage
                          ? null
                          : () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                TextField(
                  controller: _draft,
                  focusNode: _focus,
                  autofocus: true,
                  readOnly: _sending,
                  minLines: 2,
                  maxLines: 4,
                  maxLength: 1000,
                  onChanged: _textChanged,
                  onTap: () {
                    if (_showStickers) setState(() => _showStickers = false);
                  },
                  decoration: InputDecoration(
                    hintText: reply == null ? '写下你的回应' : '回复这条评论',
                    counterText: '',
                    filled: true,
                  ),
                ),
                if (_selectedSticker case final sticker?)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: InputChip(
                      label: Text('${sticker['altText'] ?? '已选贴纸'}'),
                      avatar: _pickerSticker(sticker, size: 28),
                      onDeleted: _sending
                          ? null
                          : () => setState(() => _selectedSticker = null),
                    ),
                  ),
                if (_error case final error?)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      error,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ),
                const SizedBox(height: 8),
                if (_mediaIds.isNotEmpty)
                  SizedBox(
                    height: 64,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: _mediaIds.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (context, index) => Stack(
                        children: [
                          _CommentMedia(
                            api: widget.api,
                            ids: [_mediaIds[index]],
                            size: 64,
                          ),
                          Positioned(
                            right: -8,
                            top: -8,
                            child: IconButton(
                              iconSize: 18,
                              tooltip: '移除图片 ${index + 1}',
                              onPressed: _sending || _uploadingImage
                                  ? null
                                  : () => setState(
                                      () => _mediaIds.removeAt(index),
                                    ),
                              icon: const Icon(Icons.cancel),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                Row(
                  children: [
                    if (widget.membersLoader != null)
                      IconButton(
                        tooltip: '提及成员',
                        onPressed:
                            _sending || _uploadingImage || _choosingMention
                            ? null
                            : _pickMention,
                        icon: const Icon(Icons.alternate_email),
                      ),
                    IconButton(
                      tooltip: '添加图片',
                      onPressed: _sending || _uploadingImage
                          ? null
                          : _pickImages,
                      icon: _uploadingImage
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.image_outlined),
                    ),
                    IconButton(
                      tooltip: _showStickers ? '收起表情' : '选择表情',
                      onPressed: _sending ? null : _toggleStickers,
                      isSelected: _showStickers,
                      selectedIcon: Icon(
                        Icons.emoji_emotions,
                        color: theme.colorScheme.primary,
                      ),
                      icon: const Icon(Icons.emoji_emotions_outlined),
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed:
                          _sending ||
                              _uploadingImage ||
                              _choosingMention ||
                              (_draft.text.trim().isEmpty &&
                                  _selectedSticker == null &&
                                  _mediaIds.isEmpty)
                          ? null
                          : _send,
                      child: Text(_sending ? '发送中…' : '发送'),
                    ),
                  ],
                ),
                if (_showStickers) _buildStickerPicker(theme),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStickerPicker(ThemeData theme) => FutureBuilder<StickerFeed>(
    future: _stickers,
    builder: (context, snapshot) {
      if (snapshot.connectionState == ConnectionState.waiting) {
        return const SizedBox(
          height: 120,
          child: Center(child: CircularProgressIndicator()),
        );
      }
      final feed = snapshot.data;
      if (feed == null) {
        return Center(
          child: TextButton.icon(
            onPressed: () =>
                setState(() => _stickers = widget.api.stickerFeed()),
            icon: const Icon(Icons.refresh),
            label: const Text('表情加载失败，重试'),
          ),
        );
      }

      final labels = {_recentCollection: '最近使用'};
      final collections = <String, List<Map<String, dynamic>>>{
        _recentCollection: [],
      };
      final active = <Object?, Map<String, dynamic>>{};
      for (final sticker in feed.items) {
        final name = '${sticker['pack'] ?? '其他'}';
        final packId = '${sticker['packId'] ?? ''}';
        final key = packId.isEmpty ? 'name:$name' : 'id:$packId';
        labels[key] = name;
        (collections[key] ??= []).add(sticker);
        active[sticker['id']] = sticker;
      }
      final recent = collections[_recentCollection]!;
      for (final sticker in feed.recent) {
        final available = active.remove(sticker['id']);
        if (available != null) recent.add(available);
      }
      final collection = collections.containsKey(_stickerCollection)
          ? _stickerCollection!
          : recent.isNotEmpty || labels.length == 1
          ? _recentCollection
          : labels.keys.elementAt(1);
      final stickers = collections[collection]!;
      final tabs = labels.entries.toList();

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: 56,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: tabs.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final MapEntry(key: key, value: name) = tabs[index];
                return Center(
                  child: ChoiceChip(
                    showCheckmark: false,
                    avatar: ExcludeSemantics(
                      child: key == _recentCollection
                          ? const Icon(Icons.history, size: 18)
                          : _pickerSticker(collections[key]!.first, size: 22),
                    ),
                    label: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 156),
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    selected: collection == key,
                    onSelected: _sending
                        ? null
                        : (_) => setState(() => _stickerCollection = key),
                  ),
                );
              },
            ),
          ),
          Material(
            borderRadius: BorderRadius.circular(16),
            color: theme.colorScheme.surfaceContainerLow,
            child: SizedBox(
              height: 162,
              child: stickers.isEmpty
                  ? Center(
                      child: Text(
                        labels.length == 1 ? '暂时没有可用表情' : '还没有最近使用的表情',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : GridView.builder(
                      key: ValueKey(collection),
                      primary: false,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      gridDelegate:
                          const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 64,
                            mainAxisExtent: 54,
                          ),
                      itemCount: stickers.length,
                      itemBuilder: (context, index) {
                        final sticker = stickers[index];
                        final selected =
                            _selectedSticker?['id'] == sticker['id'];
                        return IconButton(
                          tooltip: '${sticker['altText'] ?? '表情'}',
                          isSelected: selected,
                          style: IconButton.styleFrom(
                            padding: const EdgeInsets.all(4),
                            backgroundColor: selected
                                ? theme.colorScheme.secondaryContainer
                                : null,
                          ),
                          onPressed: _sending
                              ? null
                              : () => setState(() {
                                  _selectedSticker = selected ? null : sticker;
                                }),
                          icon: _pickerSticker(sticker, size: 42),
                        );
                      },
                    ),
            ),
          ),
        ],
      );
    },
  );

  Widget _pickerSticker(Map<String, dynamic> sticker, {required double size}) =>
      _CommentSticker(
        api: widget.api,
        id: '${sticker['id']}',
        version: (sticker['version'] as num).toInt(),
        label: '${sticker['altText'] ?? '贴纸'}',
        size: size,
      );
}

class _CommentSticker extends StatelessWidget {
  const _CommentSticker({
    required this.api,
    required this.id,
    required this.version,
    required this.label,
    required this.size,
  });

  final ClaraApi api;
  final String id;
  final int version;
  final String label;
  final double size;

  @override
  Widget build(BuildContext context) => Image.network(
    api.stickerImage(id, version).toString(),
    headers: api.mediaHeaders,
    semanticLabel: label,
    width: size,
    height: size,
    fit: BoxFit.contain,
    errorBuilder: (_, _, _) => const Icon(Icons.emoji_emotions_outlined),
  );
}

Future<void> _showCommentImages(
  BuildContext context,
  ClaraApi api,
  List<GalleryAsset> images, {
  int initial = 0,
}) => showGalleryPreview(
  context,
  assets: images,
  initial: initial,
  buildMedia: (_, image, _) => InteractiveViewer(
    maxScale: 4,
    child: SizedBox.expand(
      child: Image.network(
        image.id,
        headers: api.mediaHeaders,
        semanticLabel: image.name,
        fit: BoxFit.contain,
        loadingBuilder: (context, child, progress) => progress == null
            ? child
            : const Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
        errorBuilder: (_, _, _) => const Center(
          child: Text('图片无法加载', style: TextStyle(color: Colors.white)),
        ),
      ),
    ),
  ),
);

class _CommentPreviewButton extends StatelessWidget {
  const _CommentPreviewButton({
    required this.label,
    required this.onTap,
    required this.child,
  });

  final String label;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: label,
    onTap: onTap,
    excludeSemantics: true,
    child: Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(onTap: onTap, child: child),
      ),
    ),
  );
}

class _CommentMedia extends StatelessWidget {
  const _CommentMedia({
    required this.api,
    required this.ids,
    this.size = 84,
    this.onPreview,
  });

  final ClaraApi api;
  final List<String> ids;
  final double size;
  final ValueChanged<int>? onPreview;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [for (final (index, id) in ids.indexed) _thumbnail(index, id)],
  );

  Widget _thumbnail(int index, String id) {
    final image = Image.network(
      api.mediaImage(id).toString(),
      headers: api.mediaHeaders,
      width: size,
      height: size,
      fit: BoxFit.cover,
      cacheWidth: 252,
      errorBuilder: (context, _, _) => Container(
        width: size,
        height: size,
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        alignment: Alignment.center,
        child: const Icon(Icons.broken_image_outlined),
      ),
    );
    if (onPreview case final open?) {
      return _CommentPreviewButton(
        label: '查看照片 ${index + 1}',
        onTap: () => open(index),
        child: image,
      );
    }
    return ClipRRect(borderRadius: BorderRadius.circular(8), child: image);
  }
}
