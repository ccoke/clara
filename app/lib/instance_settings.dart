import 'dart:async';

import 'package:flutter/material.dart';

import 'api.dart';
import 'instance_ops_settings.dart';
import 'instance_security_settings.dart';
import 'instance_sharing_settings.dart';
import 'instance_source_settings.dart';

enum InstanceSettingSection {
  connection('connection', '连接地址', Icons.dns_outlined),
  security('security', '登录安全', Icons.shield_outlined),
  webdav('webdav', 'WebDAV', Icons.storage_outlined, '配置多个服务器地址与账号'),
  album('album', 'AI 相册', Icons.photo_library_outlined, '飞牛 NAS · 配置后开启'),
  copy('copy', 'AI 文案', Icons.edit_note_outlined, 'OpenAI 兼容接口或 Anthropic'),
  feishu('feishu', '飞书通知', Icons.notifications_outlined),
  origin('public-origin', '分享链接域名', Icons.link_outlined),
  statistics('statistics', '分享访客统计', Icons.bar_chart_outlined),
  system('system', '存储与 GPU', Icons.memory_outlined),
  stickers('stickers', '表情包', Icons.emoji_emotions_outlined);

  const InstanceSettingSection(
    this.path,
    this.title,
    this.icon, [
    this.subtitle,
  ]);
  final String path;
  final String title;
  final IconData icon;
  final String? subtitle;
}

class InstanceSettingsPage extends StatefulWidget {
  const InstanceSettingsPage({
    super.key,
    required this.api,
    this.initialSection,
  });

  final ClaraApi api;
  final InstanceSettingSection? initialSection;

  @override
  State<InstanceSettingsPage> createState() => _InstanceSettingsPageState();
}

class _InstanceSettingsPageState extends State<InstanceSettingsPage> {
  bool _checking = true;
  bool _administrator = false;
  bool _openedInitialSection = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_checkAccess());
  }

  Future<void> _checkAccess() async {
    try {
      final account = await widget.api.me().timeout(
        const Duration(seconds: 15),
      );
      if (!mounted) return;
      final administrator = account['role'] == 'administrator';
      setState(() {
        _checking = false;
        _administrator = administrator;
        _error = null;
      });
      final section = widget.initialSection;
      if (administrator && section != null && !_openedInitialSection) {
        _openedInitialSection = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && ModalRoute.of(context)?.isCurrent == true) {
            _openSection(section);
          }
        });
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _administrator = false;
        _error = _settingsError(error, '无法检查实例管理权限，请检查连接后重试。');
      });
    }
  }

  void _openSection(InstanceSettingSection section) {
    final api = widget.api;
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(title: Text(section.title)),
          body: SafeArea(
            child: switch (section) {
              InstanceSettingSection.connection => _ConnectionSettings(
                api: api,
              ),
              InstanceSettingSection.security => InstanceSecuritySettings(
                api: api,
              ),
              InstanceSettingSection.webdav ||
              InstanceSettingSection.album ||
              InstanceSettingSection.copy => buildInstanceSourceSettings(
                api,
                section.path,
              ),
              InstanceSettingSection.feishu ||
              InstanceSettingSection.origin ||
              InstanceSettingSection.statistics => buildInstanceSharingSettings(
                api,
                section.path,
              ),
              _ => buildInstanceOpsSettings(api, section.path),
            },
          ),
        ),
      ),
    );
  }

  Widget _group(List<InstanceSettingSection> sections, {String? title}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 18, 12, 6),
            child: Text(title, style: Theme.of(context).textTheme.titleSmall),
          ),
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (final (index, section) in sections.indexed) ...[
                if (index > 0) const Divider(height: 1, indent: 56),
                ListTile(
                  leading: Icon(section.icon),
                  title: Text(section.title),
                  subtitle: switch (section) {
                    InstanceSettingSection.connection => Text(
                      widget.api.baseUrl,
                      overflow: TextOverflow.ellipsis,
                    ),
                    _ =>
                      section.subtitle == null ? null : Text(section.subtitle!),
                  },
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openSection(section),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('实例设置')),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _group([
            InstanceSettingSection.connection,
            if (_administrator) InstanceSettingSection.security,
            if (_administrator) ...[
              InstanceSettingSection.webdav,
              InstanceSettingSection.album,
              InstanceSettingSection.copy,
            ],
          ]),
          if (_checking)
            const Padding(
              padding: EdgeInsets.all(16),
              child: LinearProgressIndicator(),
            )
          else if (_error case final error?)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(error),
                  TextButton(
                    onPressed: () {
                      setState(() => _checking = true);
                      unawaited(_checkAccess());
                    },
                    child: const Text('重试'),
                  ),
                ],
              ),
            )
          else if (_administrator) ...[
            _group(const [
              InstanceSettingSection.feishu,
              InstanceSettingSection.origin,
              InstanceSettingSection.statistics,
            ], title: '通知与分享'),
            _group(const [
              InstanceSettingSection.system,
              InstanceSettingSection.stickers,
            ], title: '运维'),
          ] else
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('管理配置需要实例管理员权限。'),
            ),
        ],
      ),
    ),
  );
}

class _ConnectionSettings extends StatefulWidget {
  const _ConnectionSettings({required this.api});

  final ClaraApi api;

  @override
  State<_ConnectionSettings> createState() => _ConnectionSettingsState();
}

class _ConnectionSettingsState extends State<_ConnectionSettings> {
  Map<String, dynamic>? _instance;
  bool _checking = false;
  String? _status;

  @override
  void initState() {
    super.initState();
    unawaited(_check());
  }

  Future<void> _check() async {
    setState(() => _checking = true);
    try {
      final instance = await widget.api.instance().timeout(
        const Duration(seconds: 15),
      );
      if (!mounted) return;
      setState(() {
        _instance = instance;
        _status = '实例连接正常。';
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _status = _settingsError(error, '实例连接失败，请检查地址和网络。'));
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      Card(
        child: Column(
          children: [
            ListTile(
              title: const Text('连接地址'),
              subtitle: SelectableText(widget.api.baseUrl),
            ),
            ListTile(
              title: const Text('实例名称'),
              subtitle: Text('${_instance?['name'] ?? '—'}'),
            ),
            ListTile(
              title: const Text('版本'),
              subtitle: Text('${_instance?['version'] ?? '—'}'),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          onPressed: _checking ? null : _check,
          icon: const Icon(Icons.refresh),
          label: const Text('检查连接'),
        ),
      ),
      if (_checking) const LinearProgressIndicator(),
      if (_status case final status?)
        Padding(padding: const EdgeInsets.only(top: 8), child: Text(status)),
    ],
  );
}

String _settingsError(Object error, String fallback) =>
    error is ClaraApiException ? error.message : fallback;
