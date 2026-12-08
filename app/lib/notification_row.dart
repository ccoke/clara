import 'package:flutter/material.dart';

import 'api.dart';
import 'cached_avatar.dart';
import 'capsule_media_cache.dart';

class NotificationRow extends StatelessWidget {
  const NotificationRow({
    required this.api,
    required this.cacheScope,
    required this.message,
    required this.time,
    required this.onOpen,
    this.onReply,
    this.onLike,
    super.key,
  });

  final ClaraApi api;
  final String? cacheScope;
  final Map<String, dynamic> message;
  final String time;
  final VoidCallback onOpen;
  final VoidCallback? onReply;
  final VoidCallback? onLike;

  String _field(String name) => message[name] as String? ?? '';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final metadata = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final actor = _field('actorName');
    final actorId = _field('actorId');
    final version = _field('avatarVersion');
    final kind = _field('kind');
    final (action, icon) = switch (kind) {
      'comment' => ('评论了你的胶囊', Icons.chat_bubble_outline),
      'comment_reply' => ('回复了你的评论', Icons.reply),
      'comment_mention' => ('在评论中提到了你', Icons.alternate_email),
      'like' => ('赞了你的胶囊', Icons.favorite_outline),
      'new_capsule' => ('发布了新胶囊', Icons.auto_awesome_outlined),
      _ => ('发来一条消息', Icons.notifications_outlined),
    };
    final placeholder = actor.isEmpty
        ? Icon(icon, size: 19)
        : Text(actor.characters.first);
    final body = _field('commentBody').trim();
    final attachments = [
      if (message['commentHasImage'] == true) '[图片]',
      if (message['commentHasSticker'] == true) '[贴纸]',
    ];
    final comment = [if (body.isNotEmpty) body, ...attachments].join(' ');
    final quote = message['parentDeleted'] == true
        ? '原评论已删除'
        : _field('quotedBody').trim();
    final capsule = _field('capsuleTitle');
    final cover = _field('coverMediaId');
    final liked = message['commentLikedByMe'] == true;
    final unread = message['read'] != true;

    return InkWell(
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 15),
        child: Row(
          spacing: 11,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Badge(
              isLabelVisible: unread,
              backgroundColor: colors.primary,
              child: CircleAvatar(
                radius: 19,
                backgroundColor: colors.secondaryContainer,
                foregroundColor: colors.onSecondaryContainer,
                child: actorId.isEmpty || version.isEmpty
                    ? placeholder
                    : ClipOval(
                        child: CachedAvatarImage(
                          api: api,
                          url:
                              '${api.baseUrl}/notifications/${Uri.encodeComponent(_field('id'))}/avatar'
                              '?user=${Uri.encodeQueryComponent(actorId)}&v=${Uri.encodeQueryComponent(version)}',
                          size: 38,
                          cacheWidth: 96,
                          errorBuilder: (_, _, _) => placeholder,
                        ),
                      ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (actor.isNotEmpty) ...[
                    Text(actor, style: theme.textTheme.titleSmall),
                    const SizedBox(height: 3),
                    Text('$action · $time', style: metadata),
                  ] else ...[
                    Text(_field('body'), style: theme.textTheme.titleSmall),
                    const SizedBox(height: 3),
                    Text(time, style: metadata),
                  ],
                  if (comment.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        comment,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  if (quote.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.only(top: 6),
                      padding: const EdgeInsets.only(left: 8),
                      decoration: BoxDecoration(
                        border: Border(
                          left: BorderSide(
                            color: colors.outlineVariant,
                            width: 2,
                          ),
                        ),
                      ),
                      child: Text(
                        quote,
                        style: metadata,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  if (onReply != null)
                    Wrap(
                      spacing: 8,
                      children: [
                        ActionChip(
                          label: const Text('回复'),
                          avatar: const Icon(Icons.reply, size: 16),
                          onPressed: onReply,
                        ),
                        ActionChip(
                          label: Text(liked ? '已赞' : '赞'),
                          avatar: Icon(
                            liked ? Icons.favorite : Icons.favorite_outline,
                            size: 16,
                            color: liked ? colors.error : null,
                          ),
                          onPressed: onLike,
                        ),
                      ],
                    ),
                ],
              ),
            ),
            if (cover.isNotEmpty || capsule.isNotEmpty)
              _NotificationCover(
                key: ValueKey((cacheScope, cover)),
                api: api,
                scope: cacheScope,
                id: cover,
                title: capsule,
              ),
          ],
        ),
      ),
    );
  }
}

class _NotificationCover extends StatefulWidget {
  const _NotificationCover({
    required this.api,
    required this.scope,
    required this.id,
    required this.title,
    super.key,
  });

  final ClaraApi api;
  final String? scope;
  final String id;
  final String title;

  @override
  State<_NotificationCover> createState() => _NotificationCoverState();
}

class _NotificationCoverState extends State<_NotificationCover> {
  late final Future<CapsuleMediaPreview>? _preview =
      widget.scope == null || widget.id.isEmpty
      ? null
      : CapsuleMediaCache.shared.load(
          scope: widget.scope!,
          api: widget.api,
          mediaId: widget.id,
        );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      label: widget.title.isEmpty ? '胶囊预览' : widget.title,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: SizedBox.square(
          dimension: 48,
          child: FutureBuilder(
            future: _preview,
            builder: (context, snapshot) {
              final bytes = snapshot.data?.thumbnail;
              if (bytes != null) return Image.memory(bytes, fit: BoxFit.cover);
              return ColoredBox(
                color: theme.colorScheme.surfaceContainerHighest,
                child: Center(
                  child: widget.title.isEmpty
                      ? const Icon(Icons.collections_outlined, size: 18)
                      : Padding(
                          padding: const EdgeInsets.all(4),
                          child: Text(
                            widget.title,
                            style: theme.textTheme.labelSmall,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
