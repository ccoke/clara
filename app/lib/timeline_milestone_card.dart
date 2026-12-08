import 'package:flutter/material.dart';

import 'api.dart';
import 'capsule_media_cache.dart';

class TimelineMilestoneCard extends StatelessWidget {
  const TimelineMilestoneCard({
    super.key,
    required this.item,
    required this.api,
    required this.cacheScope,
    required this.onTap,
  });

  final CapsuleItem item;
  final ClaraApi api;
  final String cacheScope;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final title = item.title.trim();
    final body = item.body.trim();
    final hasTitle = title.isNotEmpty && title != '时间胶囊';
    final excerpt =
        RegExp(r'^[^。！？!?\n]+[。！？!?]?').stringMatch(body)?.trim() ?? body;
    final label = hasTitle
        ? title
        : excerpt.isNotEmpty
        ? excerpt
        : '时间胶囊';
    final date = item.eventDate;
    final mediaId = item.mediaIds.firstOrNull;

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            spacing: 12,
            children: [
              if (mediaId != null)
                _MilestoneCover(
                  key: ValueKey(mediaId),
                  api: api,
                  scope: cacheScope,
                  mediaId: mediaId,
                )
              else
                Icon(Icons.star, size: 24, color: theme.colorScheme.primary),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 4,
                  children: [
                    Text(
                      date == null ? '日期未记录' : '${date.month}月${date.day}日',
                      style: secondary,
                    ),
                    Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall,
                    ),
                    if (hasTitle && excerpt.isNotEmpty && excerpt != title)
                      Text(
                        excerpt,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: secondary,
                      ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MilestoneCover extends StatefulWidget {
  const _MilestoneCover({
    super.key,
    required this.api,
    required this.scope,
    required this.mediaId,
  });

  final ClaraApi api;
  final String scope;
  final String mediaId;

  @override
  State<_MilestoneCover> createState() => _MilestoneCoverState();
}

class _MilestoneCoverState extends State<_MilestoneCover> {
  late Future<CapsuleMediaPreview> _preview = _load();

  Future<CapsuleMediaPreview> _load() => CapsuleMediaCache.shared.load(
    scope: widget.scope,
    api: widget.api,
    mediaId: widget.mediaId,
  );

  @override
  void didUpdateWidget(covariant _MilestoneCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.scope != widget.scope ||
        oldWidget.mediaId != widget.mediaId) {
      _preview = _load();
    }
  }

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 56,
    child: ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: ColoredBox(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        child: FutureBuilder<CapsuleMediaPreview>(
          future: _preview,
          builder: (_, snapshot) {
            final preview = snapshot.data;
            final placeholder = Icon(
              preview?.isVideo == true
                  ? Icons.play_circle_outline
                  : Icons.photo_outlined,
              size: 20,
            );
            final thumbnail = preview?.thumbnail;
            return thumbnail == null
                ? placeholder
                : Image.memory(
                    thumbnail,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => placeholder,
                  );
          },
        ),
      ),
    ),
  );
}
