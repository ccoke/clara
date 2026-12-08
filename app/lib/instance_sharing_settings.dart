import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';

Widget buildInstanceSharingSettings(ClaraApi api, String section) =>
    _InstanceSharingSettings(
      key: ValueKey(section),
      api: api,
      section: section,
    );

enum _SharingSetting {
  feishu(
    '/integrations/feishu-webhook',
    '/integrations/feishu-webhook',
    '保存设置',
  ),
  origin('/settings/public-origin', '/settings/public-origin', '保存分享域名'),
  statistics(
    '/settings/share-statistics',
    '/settings/share-statistics',
    '保存统计设置',
  );

  const _SharingSetting(this.readPath, this.writePath, this.saveLabel);

  final String readPath;
  final String writePath;
  final String saveLabel;
}

const _feishuEvents = {'new_capsule': '新胶囊发布', 'comment': '新评论', 'like': '新点赞'};

class _InstanceSharingSettings extends StatefulWidget {
  const _InstanceSharingSettings({
    required this.api,
    required this.section,
    super.key,
  });

  final ClaraApi api;
  final String section;

  @override
  State<_InstanceSharingSettings> createState() =>
      _InstanceSharingSettingsState();
}

class _InstanceSharingSettingsState extends State<_InstanceSharingSettings> {
  final _form = GlobalKey<FormState>();
  final _value = TextEditingController();
  late final _SharingSetting _setting;
  final _events = <String>{};
  bool _loading = true;
  bool _saving = false;
  bool _enabled = false;
  String _savedWebhook = '';
  bool _testing = false;
  String? _testFeedback;
  bool _testFailed = false;
  bool _locked = false;
  String _effectiveOrigin = '';
  bool _savedStatisticsEnabled = false;
  int _savedRetention = 90;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _setting = switch (widget.section) {
      'feishu' => _SharingSetting.feishu,
      'public-origin' => _SharingSetting.origin,
      'statistics' => _SharingSetting.statistics,
      _ => throw ArgumentError.value(widget.section, 'section'),
    };
    _load();
  }

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  String _errorMessage(Object error) =>
      error is HttpException ? error.message : '无法连接实例，请稍后重试。';

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final data = await widget.api.instanceAdminJson('GET', _setting.readPath);
      if (!mounted) return;
      setState(() {
        switch (_setting) {
          case _SharingSetting.feishu:
            final events = data['events'];
            _events
              ..clear()
              ..addAll(events is List ? events.whereType<String>() : const []);
            _enabled = data['enabled'] == true;
            _savedWebhook = data['url'] as String? ?? '';
            _value.text = _savedWebhook;
          case _SharingSetting.origin:
            _locked = data['locked'] == true;
            _effectiveOrigin = data['effectiveOrigin'] as String? ?? '';
            _value.text = data['publicOrigin'] as String? ?? '';
          case _SharingSetting.statistics:
            _savedStatisticsEnabled = _enabled = data['enabled'] == true;
            _savedRetention = (data['retentionDays'] as num?)?.toInt() ?? 90;
            _value.text = '$_savedRetention';
        }
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadError = _errorMessage(error);
        _loading = false;
      });
    }
  }

  Future<void> _save() async {
    if (_saving ||
        _testing ||
        _locked ||
        !(_form.currentState?.validate() ?? false)) {
      return;
    }
    final value = _value.text.trim();
    if (_setting == _SharingSetting.feishu &&
        _enabled &&
        (_events.isEmpty || (_savedWebhook.isEmpty && value.isEmpty))) {
      _notify('启用飞书通知前需填写 Webhook 并选择至少一个事件。');
      return;
    }
    final body = switch (_setting) {
      _SharingSetting.feishu => {
        'enabled': _enabled,
        'url': value,
        'events': _events.toList(),
      },
      _SharingSetting.origin => {'publicOrigin': value},
      _SharingSetting.statistics => {
        'enabled': _enabled,
        'retentionDays': int.parse(value),
      },
    };
    FocusScope.of(context).unfocus();
    setState(() => _saving = true);
    try {
      final data = await widget.api.instanceAdminJson(
        'PUT',
        _setting.writePath,
        body: body,
      );
      if (!mounted) return;
      setState(() {
        switch (_setting) {
          case _SharingSetting.feishu:
            if (value.isNotEmpty) _savedWebhook = value;
            _value.text = _savedWebhook;
          case _SharingSetting.origin:
            _value.text = data['publicOrigin'] as String? ?? value;
            _effectiveOrigin = _value.text;
          case _SharingSetting.statistics:
            _savedStatisticsEnabled = data['enabled'] == true;
            _savedRetention =
                (data['retentionDays'] as num?)?.toInt() ?? int.parse(value);
            _value.text = '$_savedRetention';
        }
      });
      _notify('设置已保存。');
    } catch (error) {
      if (mounted) _notify(_errorMessage(error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _notify(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _description(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 20),
    child: Text(text, style: Theme.of(context).textTheme.bodyMedium),
  );

  Widget _status(String text) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    ),
  );

  Future<void> _testFeishu() async {
    final endpoint = _value.text.trim();
    if (_testing || _saving || endpoint.isEmpty) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _testing = true;
      _testFeedback = null;
      _testFailed = false;
    });
    try {
      await widget.api.instanceAdminJson(
        'POST',
        '/integrations/feishu-webhook/test',
        body: {'url': endpoint},
      );
      if (mounted) {
        setState(() => _testFeedback = '测试消息已发送，请在飞书群里查看。');
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _testFeedback = _errorMessage(error);
          _testFailed = true;
        });
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  List<Widget> _feishuFields() {
    final busy = _saving || _testing;
    final theme = Theme.of(context);
    return [
      Card.outlined(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('机器人连接', style: theme.textTheme.titleMedium),
              const SizedBox(height: 12),
              TextFormField(
                controller: _value,
                enabled: !busy,
                keyboardType: TextInputType.url,
                autocorrect: false,
                enableSuggestions: false,
                maxLines: 2,
                minLines: 1,
                onChanged: (_) => setState(() => _testFeedback = null),
                decoration: const InputDecoration(
                  labelText: 'Webhook 地址',
                  hintText: '粘贴飞书群机器人的 Webhook',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.link),
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: busy || _value.text.trim().isEmpty
                    ? null
                    : _testFeishu,
                icon: _testing
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_outlined),
                label: Text(_testing ? '正在发送…' : '发送测试消息'),
              ),
              if (_testFeedback case final feedback?)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      feedback,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: _testFailed
                            ? theme.colorScheme.error
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      Card.outlined(
        margin: EdgeInsets.zero,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              title: const Text('订阅通知'),
              value: _enabled,
              onChanged: busy
                  ? null
                  : (value) => setState(() => _enabled = value),
            ),
            const Divider(height: 1, indent: 16, endIndent: 16),
            for (final event in _feishuEvents.entries)
              CheckboxListTile(
                title: Text(event.value),
                value: _events.contains(event.key),
                onChanged: busy
                    ? null
                    : (checked) => setState(() {
                        if (checked == true) {
                          _events.add(event.key);
                        } else {
                          _events.remove(event.key);
                        }
                      }),
              ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _originFields() => [
    _description('生成分享链接时使用此地址。请输入可从外网访问的 HTTPS 基础地址。'),
    TextFormField(
      controller: _value,
      readOnly: _locked,
      enabled: !_saving,
      keyboardType: TextInputType.url,
      autocorrect: false,
      decoration: InputDecoration(
        labelText: '公网基础地址',
        hintText: 'https://family.example.com',
        suffixIcon: _locked ? const Icon(Icons.lock_outline) : null,
      ),
    ),
    _status(
      _locked
          ? '当前生效地址：${_effectiveOrigin.isEmpty ? '未设置' : _effectiveOrigin}。由部署环境变量锁定。'
          : _effectiveOrigin.isNotEmpty
          ? '当前生效地址：$_effectiveOrigin'
          : '未设置分享域名，链接将使用实例默认地址。',
    ),
  ];

  List<Widget> _statisticsFields() => [
    _description('统计有效分享页的打开次数，通过浏览器的匿名标识统计独立访客。'),
    SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('启用分享访问统计'),
      value: _enabled,
      onChanged: _saving ? null : (value) => setState(() => _enabled = value),
    ),
    const SizedBox(height: 12),
    TextFormField(
      controller: _value,
      enabled: !_saving,
      decoration: const InputDecoration(labelText: '保留天数（1–90）'),
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      validator: (value) {
        final days = int.tryParse(value?.trim() ?? '');
        return days == null || days < 1 || days > 90 ? '请输入 1 至 90 天' : null;
      },
    ),
    _status(
      _savedStatisticsEnabled ? '统计已启用 · 保留 $_savedRetention 天' : '统计已关闭',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_loadError case final error?) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _status(error),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(onPressed: _load, child: const Text('重试')),
          ),
        ],
      );
    }
    return Form(
      key: _form,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          ...switch (_setting) {
            _SharingSetting.feishu => _feishuFields(),
            _SharingSetting.origin => _originFields(),
            _SharingSetting.statistics => _statisticsFields(),
          },
          if (!_locked) ...[
            const SizedBox(height: 12),
            Align(
              alignment: _setting == _SharingSetting.feishu
                  ? Alignment.centerRight
                  : Alignment.centerLeft,
              child: FilledButton(
                onPressed: _saving || _testing ? null : _save,
                child: Text(_saving ? '保存中…' : _setting.saveLabel),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
