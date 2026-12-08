import 'package:flutter/material.dart';

import 'api.dart';
import 'share_models.dart';

class CapsuleShareDestinationField extends StatelessWidget {
  const CapsuleShareDestinationField({
    super.key,
    required this.api,
    required this.selected,
    required this.onChanged,
    this.capsuleId,
  });

  final ClaraApi api;
  final ShareCollection? selected;
  final ValueChanged<ShareCollection?> onChanged;
  final String? capsuleId;

  Future<void> _pick(BuildContext context) async {
    FocusScope.of(context).unfocus();
    final result = await showDialog<({ShareCollection? collection})>(
      context: context,
      builder: (context) => _DestinationDialog(
        api: api,
        selected: selected,
        capsuleId: capsuleId,
      ),
    );
    if (context.mounted && result != null) onChanged(result.collection);
  }

  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.collections_bookmark_outlined),
    title: const Text('加入分享合集'),
    subtitle: Text(selected?.name ?? '选填'),
    trailing: const Icon(Icons.chevron_right),
    onTap: () => _pick(context),
  );
}

class _DestinationDialog extends StatefulWidget {
  const _DestinationDialog({
    required this.api,
    required this.selected,
    required this.capsuleId,
  });

  final ClaraApi api;
  final ShareCollection? selected;
  final String? capsuleId;

  @override
  State<_DestinationDialog> createState() => _DestinationDialogState();
}

class _DestinationDialogState extends State<_DestinationDialog> {
  late Future<List<ShareCollection>> _collections = widget.api.shares();

  void _choose(ShareCollection? collection) {
    Navigator.pop(context, (collection: collection));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('加入分享合集'),
    scrollable: true,
    content: SizedBox(
      width: 360,
      child: FutureBuilder<List<ShareCollection>>(
        future: _collections,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('无法读取分享合集。'),
                TextButton(
                  onPressed: () =>
                      setState(() => _collections = widget.api.shares()),
                  child: const Text('重试'),
                ),
              ],
            );
          }
          final active = snapshot.data!.where(
            (item) => item.status == ShareStatus.active,
          );
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (active.isEmpty)
                const Text('没有生效中的分享合集。')
              else
                const Text('保存后，合集原有链接可查看这条胶囊及其当前素材。'),
              for (final item in active)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(item.name),
                  subtitle: item.capsuleIds.contains(widget.capsuleId)
                      ? const Text('已在此合集')
                      : null,
                  trailing: item.id == widget.selected?.id
                      ? const Icon(Icons.check)
                      : null,
                  enabled: !item.capsuleIds.contains(widget.capsuleId),
                  onTap: () => _choose(item),
                ),
            ],
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      if (widget.selected != null)
        TextButton(onPressed: () => _choose(null), child: const Text('清除所选合集')),
    ],
  );
}
