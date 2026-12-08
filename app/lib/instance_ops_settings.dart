import 'dart:io';

import 'package:flutter/material.dart';

import 'api.dart';
import 'sticker_collections.dart';

Widget buildInstanceOpsSettings(ClaraApi api, String section) =>
    section == 'stickers'
    ? StickerCollections(api: api)
    : _InstanceOpsSettings(api: api, section: section);

class _InstanceOpsSettings extends StatefulWidget {
  const _InstanceOpsSettings({required this.api, required this.section});

  final ClaraApi api;
  final String section;

  @override
  State<_InstanceOpsSettings> createState() => _InstanceOpsSettingsState();
}

class _InstanceOpsSettingsState extends State<_InstanceOpsSettings> {
  Map<String, dynamic>? _data;
  String? _busy;
  String? _feedback;
  bool _failed = false;

  String? get _path => switch (widget.section) {
    'system' => '/system',
    _ => null,
  };

  @override
  void initState() {
    super.initState();
    if (_path != null) _refresh();
  }

  Future<Map<String, dynamic>> _getData() =>
      widget.api.instanceAdminJson('GET', _path!);

  Future<void> _refresh() => _run('正在读取…', () async {
    final data = await _getData();
    if (mounted) setState(() => _data = data);
    return null;
  });

  Future<void> _run(
    String pending,
    Future<String?> Function() action, {
    bool refresh = false,
  }) async {
    if (_busy != null) return;
    setState(() {
      _busy = pending;
      _feedback = null;
      _failed = false;
    });
    String? feedback;
    var failed = false;
    try {
      feedback = await action();
    } catch (error) {
      feedback = _errorMessage(error);
      failed = true;
    }
    if (!mounted) return;
    if (refresh) {
      try {
        final data = await _getData();
        if (mounted) setState(() => _data = data);
      } catch (error) {
        final message = '刷新失败：${_errorMessage(error)}';
        feedback = feedback == null ? message : '$feedback\n$message';
        failed = true;
      }
    }
    if (!mounted) return;
    setState(() {
      _feedback = feedback;
      _failed = failed;
      _busy = null;
    });
    if (feedback != null && _data != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(feedback)));
    }
  }

  String _errorMessage(Object error) => switch (error) {
    HttpException() => error.message,
    FileSystemException() => '读取或保存文件失败，请重试。',
    SocketException() => '连接失败，请检查实例地址和网络。',
    _ => '操作失败，请重试。',
  };

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [_overview()],
        ),
      ),
    ),
  );

  Widget _overview() {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_busy != null) ...[
          const LinearProgressIndicator(),
          const SizedBox(height: 8),
          Semantics(liveRegion: true, child: Text(_busy!)),
          const SizedBox(height: 8),
        ],
        if (_feedback != null)
          _card(
            Semantics(
              liveRegion: true,
              child: Text(
                _feedback!,
                style: TextStyle(
                  color: _failed ? theme.colorScheme.error : null,
                ),
              ),
            ),
          ),
        switch (widget.section) {
          'system' => _systemOverview(),
          _ => const SizedBox.shrink(),
        },
      ],
    );
  }

  Widget _systemOverview() {
    final data = _data;
    final storage = data?['storage'];
    final gpu = data?['gpu'];
    final total = storage is Map ? _number(storage['totalBytes']) : 0;
    final used = storage is Map ? _number(storage['usedBytes']) : 0;
    final usage = storage is Map && storage['available'] == true
        ? '${_gib(used)} / ${_gib(total)} GiB'
        : '不可读取';
    final devices = gpu is Map ? gpu['devices'] : null;
    final available = gpu is Map && gpu['available'] == true;
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (data != null) ...[
            _title('实例存储'),
            Text(usage),
            if (total > 0) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: (used / total).clamp(0.0, 1.0).toDouble(),
              ),
            ],
            const SizedBox(height: 16),
            _title('实例 GPU（只读）'),
            Text(switch (gpu) {
              Map() when available && devices is List =>
                '容器可见设备：${devices.join('、')}',
              Map() => 'Clara 服务容器内未发现 GPU 设备',
              _ => '无法读取实例 GPU 状态',
            }),
            const SizedBox(height: 8),
            Text('检查时间 ${_date(context, data['checkedAt'])}'),
            const SizedBox(height: 12),
          ],
          const Text('这里显示运行 Clara 服务的设备，手机的 GPU 用于本机界面和播放。'),
          if (gpu is Map && !available) ...[
            const SizedBox(height: 8),
            const Text('如果部署主机有 GPU，请在容器部署配置中映射设备，重建容器后刷新状态。'),
          ],
          const SizedBox(height: 8),
          if (gpu is Map && gpu['message'] is String)
            Text(gpu['message'] as String),
          const SizedBox(height: 8),
          _refreshButton('刷新状态'),
        ],
      ),
    );
  }

  Widget _refreshButton(String label) => OutlinedButton.icon(
    onPressed: _busy == null ? _refresh : null,
    icon: const Icon(Icons.refresh),
    label: Text(label),
  );

  Widget _title(String text) =>
      Text(text, style: Theme.of(context).textTheme.titleMedium);

  Widget _card(Widget child) => Card(
    margin: const EdgeInsets.only(bottom: 12),
    child: Padding(padding: const EdgeInsets.all(16), child: child),
  );
}

num _number(Object? value) => value is num ? value : 0;

String _gib(num bytes) => (bytes / (1 << 30)).toStringAsFixed(1);

String _date(BuildContext context, Object? value) {
  if (value is! num || value <= 0) return '未知时间';
  final date = DateTime.fromMillisecondsSinceEpoch(value.toInt());
  final l10n = MaterialLocalizations.of(context);
  return '${l10n.formatCompactDate(date)} ${l10n.formatTimeOfDay(TimeOfDay.fromDateTime(date))}';
}
