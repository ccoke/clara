import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'api.dart';
import 'webdav_hls_status.dart';

Widget buildInstanceSourceSettings(ClaraApi api, String section) =>
    _InstanceSourceSettings(key: ValueKey(section), api: api, section: section);

class _InstanceSourceSettings extends StatefulWidget {
  const _InstanceSourceSettings({
    required this.api,
    required this.section,
    super.key,
  });

  final ClaraApi api;
  final String section;

  @override
  State<_InstanceSourceSettings> createState() =>
      _InstanceSourceSettingsState();
}

class _InstanceSourceSettingsState extends State<_InstanceSourceSettings> {
  final _databasePath = TextEditingController(text: '/fnnas/photo.db');
  final _nasUid = TextEditingController();
  final _mediaRoot = TextEditingController();

  final _endpoint = TextEditingController();
  final _model = TextEditingController();
  final _apiKey = TextEditingController();

  List<Map<String, dynamic>> _sources = [];
  bool _loading = true;
  bool _busy = false;
  bool _enabled = false;
  bool _configured = false;
  bool _savedEnabled = false;
  bool _secretSet = false;
  String _albumSourceId = '';
  Map<String, dynamic> _savedAlbum = {};
  String _provider = 'openai';
  String? _loadError;
  String? _feedback;
  bool _feedbackError = false;

  static const _providers = {'openai': 'OpenAI 兼容接口', 'anthropic': 'Anthropic'};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final controller in [
      _databasePath,
      _nasUid,
      _mediaRoot,
      _endpoint,
      _model,
      _apiKey,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  String _errorText(Object error) =>
      error is HttpException ? error.message : '无法完成请求，请检查实例连接。';

  Map<String, dynamic> _map(Object? value) => value is Map
      ? Map<String, dynamic>.from(value)
      : const <String, dynamic>{};

  Future<void> _load({bool refresh = false}) async {
    setState(() {
      if (refresh) {
        _busy = true;
      } else {
        _loading = true;
      }
      _loadError = null;
    });
    try {
      final data = await widget.api.instanceAdminJson('GET', '/integrations');
      if (!mounted) return;
      final sources = data['webdav'];
      setState(() {
        _sources = sources is List
            ? sources.whereType<Map>().map(_map).toList()
            : [];
        final integration = _map(
          data[widget.section == 'album' ? 'aiAlbum' : 'aiCopy'],
        );
        final config = _map(integration['config']);
        _configured = integration['configured'] == true;
        _enabled = integration['enabled'] == true;
        _savedEnabled = _enabled;
        _secretSet = integration['secretSet'] == true;
        if (widget.section == 'album') {
          _savedAlbum = config;
          _databasePath.text = '${config['databasePath'] ?? '/fnnas/photo.db'}';
          _nasUid.text = '${config['nasUid'] ?? ''}';
          _mediaRoot.text = '${config['mediaRoot'] ?? ''}';
          _albumSourceId = '${config['webdavSourceId'] ?? ''}';
        } else if (widget.section == 'copy') {
          final savedProvider = '${config['provider'] ?? 'openai'}';
          _provider = _providers.containsKey(savedProvider)
              ? savedProvider
              : 'openai';
          _endpoint.text =
              '${config['endpoint'] ?? _defaultEndpoint(_provider)}';
          _model.text = '${config['model'] ?? ''}';
        }
      });
    } catch (error) {
      if (mounted) setState(() => _loadError = _errorText(error));
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          if (refresh) _busy = false;
        });
      }
    }
  }

  Future<void> _run(Future<String> Function() action) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _feedback = null;
      _feedbackError = false;
    });
    try {
      final message = await action();
      if (mounted && message.isNotEmpty) _showFeedback(message);
    } catch (error) {
      if (mounted) _showFeedback(_errorText(error), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showFeedback(String message, {bool error = false}) {
    setState(() {
      _feedback = message;
      _feedbackError = error;
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    String? hint,
    bool secret = false,
    TextInputType? keyboardType,
  }) => TextField(
    controller: controller,
    enabled: !_busy,
    obscureText: secret,
    enableSuggestions: !secret,
    autocorrect: !secret,
    keyboardType: keyboardType,
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      border: const OutlineInputBorder(),
    ),
  );

  Widget _status(String message, {bool error = false}) =>
      _sourceStatus(context, message, error: error);

  Future<void> _openWebDavForm() async {
    final source = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(builder: (_) => _AddWebDavSourcePage(api: widget.api)),
    );
    if (!mounted || source == null) return;
    setState(() => _sources.insert(0, source));
    _showFeedback('WebDAV 来源已保存。');
  }

  String _sourcePath(Map<String, dynamic> source) =>
      '/integrations/webdav/${Uri.encodeComponent('${source['id']}')}';

  void _toggleWebDav(Map<String, dynamic> source) => _run(() async {
    final enable = source['enabled'] != true;
    final updated = await widget.api.instanceAdminJson(
      'PUT',
      _sourcePath(source),
      body: {
        for (final field in [
          'name',
          'baseUrl',
          'rootPath',
          'username',
          'previewEnabled',
          'scanHours',
        ])
          field: source[field],
        'enabled': enable,
      },
    );
    if (mounted) {
      source['enabled'] = enable;
      source['nextScanAt'] = updated['nextScanAt'];
    }
    return enable ? '来源已启用。' : '来源已停用。';
  });

  Future<void> _deleteWebDav(Map<String, dynamic> source) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除 WebDAV 来源？'),
        content: Text('删除「${source['name']}」后，将无法再从此来源选择素材。'),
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
    await _run(() async {
      await widget.api.instanceAdminJson('DELETE', _sourcePath(source));
      if (mounted) _sources.remove(source);
      return '来源已删除。';
    });
  }

  Widget _sourceCard(Map<String, dynamic> source) {
    final theme = Theme.of(context);
    final enabled = source['enabled'] == true;
    final previewEnabled = source['previewEnabled'] == true;
    final username = '${source['username'] ?? ''}';
    return Card(
      key: ValueKey(source['id']),
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        shape: const Border(),
        collapsedShape: const Border(),
        leading: Icon(
          Icons.dns_outlined,
          color: enabled ? theme.colorScheme.primary : null,
        ),
        title: Text(
          '${source['name']}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(enabled ? '已启用' : '已停用'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        children: [
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                _sourceDetail('WebDAV 地址', '${source['baseUrl']}'),
                _sourceDetail('授权根目录', '${source['rootPath'] ?? '/'}'),
                _sourceDetail('账号', username.isEmpty ? '未设置' : username),
                _sourceDetail(
                  '密码',
                  source['passwordSet'] == true ? '已加密保存' : '未设置',
                ),
                _sourceDetail(
                  '缩略图和 HLS',
                  previewEnabled ? '每 ${source['scanHours'] ?? 6} 小时扫描' : '已关闭',
                ),
                if (previewEnabled)
                  _sourceDetail(
                    '下一次扫描时间',
                    enabled ? _nextScanTime(source['nextScanAt']) : '来源已停用',
                  ),
              ],
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.video_settings_outlined),
            title: const Text('HLS 转码记录'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => _WebDavHlsRecordsPage(
                  api: widget.api,
                  sourceId: '${source['id']}',
                  sourceName: '${source['name']}',
                ),
              ),
            ),
          ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: PopupMenuButton<bool>(
              tooltip: '来源操作',
              enabled: !_busy,
              onSelected: (delete) {
                if (delete) {
                  _deleteWebDav(source);
                } else {
                  _toggleWebDav(source);
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(value: false, child: Text(enabled ? '停用' : '启用')),
                PopupMenuItem(
                  value: true,
                  child: Text(
                    '删除',
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _nextScanTime(Object? value) {
    if (value is! int) return '暂无排程信息';
    if (value <= DateTime.now().millisecondsSinceEpoch) return '等待扫描';
    final date = DateTime.fromMillisecondsSinceEpoch(value);
    final localizations = MaterialLocalizations.of(context);
    final time = localizations.formatTimeOfDay(
      TimeOfDay.fromDateTime(date),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    return '${localizations.formatCompactDate(date)} $time';
  }

  Widget _sourceDetail(String label, String value) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        SelectableText(value),
      ],
    );
  }

  List<Widget> _webDav() => [
    Align(
      alignment: AlignmentDirectional.centerEnd,
      child: FilledButton.icon(
        onPressed: _busy ? null : _openWebDavForm,
        icon: const Icon(Icons.add),
        label: const Text('添加来源'),
      ),
    ),
    if (_sources.isEmpty) _status('尚未配置 WebDAV 来源。'),
    for (final source in _sources) _sourceCard(source),
  ];

  Map<String, dynamic> _albumInput() => {
    'provider': 'fnnas',
    'enabled': _enabled,
    'databasePath': _databasePath.text.trim(),
    'nasUid': _nasUid.text.trim(),
    'mediaRoot': _mediaRoot.text.trim(),
    'webdavSourceId':
        _sources.any(
          (source) =>
              source['id'] == _albumSourceId && source['enabled'] == true,
        )
        ? _albumSourceId
        : '',
  };

  void _testAlbum() => _run(() async {
    final data = await widget.api.instanceAdminJson(
      'POST',
      '/integrations/ai-album/test',
      body: _albumInput(),
    );
    final result = _map(data['result']);
    return '只读检测通过 · 数据库版本 ${result['schemaVersion']} · '
        '${result['people']} 人 · ${result['media']} 项素材';
  });

  Future<String> _persistAlbum(
    Map<String, dynamic> config,
    bool enabled,
  ) async {
    await widget.api.instanceAdminJson(
      'PUT',
      '/integrations/ai-album',
      body: {...config, 'provider': 'fnnas', 'enabled': enabled},
    );
    if (mounted) {
      setState(() {
        _configured = true;
        _enabled = enabled;
        _savedEnabled = enabled;
        _savedAlbum = config;
        _databasePath.text = '${config['databasePath']}';
        _nasUid.text = '${config['nasUid']}';
        _mediaRoot.text = '${config['mediaRoot']}';
        _albumSourceId = '${config['webdavSourceId']}';
      });
    }
    return enabled ? 'AI 相册已启用。' : 'AI 相册已停用。';
  }

  void _discoverAlbum() => _run(() async {
    final input = _albumInput();
    final Map<String, dynamic> data;
    try {
      data = await widget.api.instanceAdminJson(
        'POST',
        '/integrations/ai-album/discover',
        body: {
          for (final key in [
            'databasePath',
            'nasUid',
            'mediaRoot',
            'webdavSourceId',
          ])
            if (input[key] != '') key: input[key],
        },
      );
    } on ClaraApiException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 405) {
        throw const HttpException('此实例暂不支持自动检测，请打开高级设置手动配置。');
      }
      rethrow;
    }
    if (!mounted) return '';
    final raw = data['candidates'];
    final candidates = raw is List
        ? raw.whereType<Map>().map(_map).toList()
        : <Map<String, dynamic>>[];
    if (candidates.isEmpty) {
      throw const HttpException('未找到可用的相册和 WebDAV 配对，请打开高级设置检查。');
    }
    final selected = candidates.length == 1
        ? candidates.single
        : await showDialog<Map<String, dynamic>>(
            context: context,
            builder: (context) => SimpleDialog(
              title: const Text('选择相册配置'),
              children: [
                for (final candidate in candidates)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, candidate),
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '${candidate['webdavSourceName']} · UID ${candidate['nasUid']}',
                      ),
                      subtitle: Text('${candidate['mediaRoot']}'),
                      trailing: const Icon(Icons.chevron_right),
                    ),
                  ),
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('取消'),
                ),
              ],
            ),
          );
    if (!mounted || selected == null) return '';
    return _persistAlbum({
      for (final key in [
        'databasePath',
        'nasUid',
        'mediaRoot',
        'webdavSourceId',
      ])
        key: selected[key],
    }, true);
  });

  List<Widget> _album() {
    final enabledSources = _sources.where(
      (source) => source['enabled'] == true,
    );
    final sourceExists = enabledSources.any(
      (source) => source['id'] == _albumSourceId,
    );
    final savedSource = _sources
        .where((source) => source['id'] == _savedAlbum['webdavSourceId'])
        .firstOrNull;
    return [
      if (_configured)
        _status(
          'AI 相册已${_savedEnabled ? '启用' : '停用'}'
          '${savedSource == null ? '' : ' · ${savedSource['name']}'}',
        )
      else
        const Text('自动匹配飞牛相册账号和 WebDAV 来源。启用后，可在时间线中关联相册人物。'),
      if (enabledSources.isEmpty) const Text('请先在实例设置中添加并启用 WebDAV 来源。'),
      FilledButton(
        onPressed: _busy || (!_savedEnabled && enabledSources.isEmpty)
            ? null
            : _configured
            ? () => _run(() => _persistAlbum(_savedAlbum, !_savedEnabled))
            : _discoverAlbum,
        child: Text(
          _configured ? (_savedEnabled ? '停用 AI 相册' : '启用 AI 相册') : '检测并启用',
        ),
      ),
      ExpansionTile(
        title: const Text('高级设置'),
        tilePadding: EdgeInsets.zero,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: _albumAdvanced(enabledSources, sourceExists),
          ),
        ],
      ),
    ];
  }

  List<Widget> _albumAdvanced(
    Iterable<Map<String, dynamic>> enabledSources,
    bool sourceExists,
  ) => [
    _field('容器内 photo.db 绝对路径', _databasePath),
    _field('飞牛 NAS UID', _nasUid),
    _field('照片本地根目录', _mediaRoot, hint: '/vol1/1000/photo'),
    DropdownButtonFormField<String>(
      key: ValueKey((sourceExists, _savedAlbum['webdavSourceId'])),
      initialValue: sourceExists ? _albumSourceId : '',
      isExpanded: true,
      decoration: const InputDecoration(labelText: '对应的 WebDAV 来源'),
      items: [
        const DropdownMenuItem(value: '', child: Text('选择已启用的来源')),
        for (final source in enabledSources)
          DropdownMenuItem(
            value: '${source['id']}',
            child: Text(
              '${source['name']} · ${source['baseUrl']}${source['rootPath']}',
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: _busy
          ? null
          : (value) => setState(() => _albumSourceId = value ?? ''),
    ),
    if (enabledSources.isEmpty)
      const Text('请先在实例设置的 WebDAV 页面添加并启用一个来源。')
    else if (_albumSourceId.isNotEmpty && !sourceExists)
      const Text('原关联来源不可用，请重新选择。')
    else
      const Text('WebDAV 的授权根目录须映射到填写的照片本地根目录。'),
    Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        OutlinedButton(
          onPressed: _busy || !sourceExists ? null : _testAlbum,
          child: const Text('检测只读数据库和照片索引'),
        ),
        FilledButton(
          onPressed: _busy || !sourceExists
              ? null
              : () => _run(
                  () => _persistAlbum(
                    _albumInput(),
                    !_configured || _savedEnabled,
                  ),
                ),
          child: Text(_configured ? '保存配置' : '保存并启用'),
        ),
      ],
    ),
  ];

  String _defaultEndpoint(String provider) => switch (provider) {
    'anthropic' => 'https://api.anthropic.com/v1',
    'openai' => 'https://api.openai.com/v1',
    _ => '',
  };

  Map<String, dynamic> _copyInput() => {
    'provider': _provider,
    'endpoint': _endpoint.text.trim(),
    'model': _model.text.trim(),
    'apiKey': _apiKey.text,
  };

  void _testCopy({bool vision = false}) => _run(() async {
    final result = await widget.api.instanceAdminJson(
      'POST',
      '/integrations/ai-copy/test',
      body: {..._copyInput(), if (vision) 'vision': true},
    );
    return '${vision ? '视觉' : 'API'} 测试通过 · ${result['elapsedMs']} 毫秒';
  });

  void _saveCopy() => _run(() async {
    final result = await widget.api.instanceAdminJson(
      'PUT',
      '/integrations/ai-copy',
      body: {..._copyInput(), 'enabled': _enabled},
    );
    if (mounted) {
      _configured = true;
      _secretSet = result['secretSet'] == true;
      _savedEnabled = _enabled;
      _apiKey.clear();
    }
    return 'AI 文案配置已保存。';
  });

  List<Widget> _copy() => [
    const Text('API Key 加密保存在实例数据卷中，已保存的密钥不会返回到 App。'),
    _status(
      _savedEnabled
          ? 'AI 文案已启用，API Key 已加密保存。'
          : _secretSet
          ? 'API Key 已加密保存，AI 文案未启用。'
          : _configured
          ? '配置已保存，尚未设置 API Key。'
          : '尚未配置 AI 文案。',
    ),
    DropdownButtonFormField<String>(
      initialValue: _provider,
      isExpanded: true,
      decoration: const InputDecoration(labelText: '接入方式'),
      items: [
        for (final option in _providers.entries)
          DropdownMenuItem(value: option.key, child: Text(option.value)),
      ],
      onChanged: _busy
          ? null
          : (value) {
              if (value == null || value == _provider) return;
              setState(() {
                if (_endpoint.text.isEmpty ||
                    _endpoint.text == _defaultEndpoint(_provider)) {
                  _endpoint.text = _defaultEndpoint(value);
                }
                _provider = value;
              });
            },
    ),
    _field('接口地址（HTTPS）', _endpoint, keyboardType: TextInputType.url),
    _field('模型', _model),
    _field(
      'API Key',
      _apiKey,
      secret: true,
      hint: _secretSet ? '沿用接入方式和地址时可留空' : null,
    ),
    _enableSwitch('启用 AI 文案生成'),
    Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        OutlinedButton(
          onPressed: _busy ? null : _testCopy,
          child: const Text('测试 API'),
        ),
        OutlinedButton(
          onPressed: _busy ? null : () => _testCopy(vision: true),
          child: const Text('测试视觉能力'),
        ),
        FilledButton(
          onPressed: _busy ? null : _saveCopy,
          child: const Text('保存配置'),
        ),
      ],
    ),
  ];

  Widget _enableSwitch(String label) => SwitchListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(label),
    value: _enabled,
    onChanged: _busy ? null : (value) => setState(() => _enabled = value),
  );

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final error = _loadError;
    final content = error != null
        ? [
            _status(error, error: true),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: OutlinedButton(onPressed: _load, child: const Text('重试')),
            ),
          ]
        : switch (widget.section) {
            'webdav' => _webDav(),
            'album' => _album(),
            'copy' => _copy(),
            _ => const <Widget>[],
          };
    final list = ListView(
      physics: widget.section == 'webdav'
          ? const AlwaysScrollableScrollPhysics()
          : null,
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                if (_busy) const LinearProgressIndicator(),
                if (widget.section != 'webdav' && _feedback != null)
                  _status(_feedback!, error: _feedbackError),
                ...content,
                if (_busy && widget.section != 'webdav') _status('正在处理…'),
              ],
            ),
          ),
        ),
      ],
    );
    return widget.section == 'webdav'
        ? RefreshIndicator(
            onRefresh: () async {
              if (!_busy) await _load(refresh: true);
            },
            child: list,
          )
        : list;
  }
}

Widget _sourceStatus(
  BuildContext context,
  String message, {
  bool error = false,
}) {
  final colors = Theme.of(context).colorScheme;
  return Semantics(
    liveRegion: true,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: error ? colors.errorContainer : colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Text(
          message,
          style: TextStyle(
            color: error ? colors.onErrorContainer : colors.onSurfaceVariant,
          ),
        ),
      ),
    ),
  );
}

class _WebDavHlsRecordsPage extends StatefulWidget {
  const _WebDavHlsRecordsPage({
    required this.api,
    required this.sourceId,
    required this.sourceName,
  });

  final ClaraApi api;
  final String sourceId;
  final String sourceName;

  @override
  State<_WebDavHlsRecordsPage> createState() => _WebDavHlsRecordsPageState();
}

class _WebDavHlsRecordsPageState extends State<_WebDavHlsRecordsPage> {
  Timer? _poll;
  final _search = TextEditingController();
  List<WebDavHlsStatus>? _records;
  WebDavHlsBatch? _batch;
  String? _error;
  bool _loading = false;
  bool _commandPending = false;
  bool _batchSupported = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  void _schedule() {
    _poll?.cancel();
    if (_batch?.polling == true ||
        _records?.any((record) => record.pending) == true) {
      _poll = Timer(
        const Duration(seconds: 2),
        () => unawaited(_load(poll: true)),
      );
    }
  }

  Future<void> _load({bool poll = false}) async {
    if (_loading || _commandPending) return;
    _poll?.cancel();
    setState(() => _loading = true);
    try {
      final previous = _batch;
      WebDavHlsBatch? batch;
      if (_batchSupported) {
        try {
          batch = await widget.api
              .webDAVHlsBatch(widget.sourceId)
              .timeout(const Duration(seconds: 12));
        } on ClaraApiException catch (error) {
          if (error.statusCode != 404 && error.statusCode != 405) rethrow;
          _batchSupported = false;
        }
      }
      if (!mounted) return;
      setState(() => _batch = batch);
      if (!poll || batch?.polling != true || previous?.id != batch?.id) {
        final records = await widget.api
            .webDAVHlsRecords(widget.sourceId)
            .timeout(const Duration(seconds: 12));
        if (!mounted) return;
        setState(() => _records = records);
      }
      if (mounted) setState(() => _error = null);
    } catch (error) {
      if (mounted) {
        setState(
          () =>
              _error = error is HttpException ? error.message : '无法读取 HLS 转码记录',
        );
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        _schedule();
      }
    }
  }

  Future<void> _command(String action) async {
    if (_commandPending || _loading) return;
    final batchId = _batch?.id;
    if (action == 'cancel') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('终止全量任务？'),
          content: const Text('当前扫描或转换会停止，已完成的 HLS 会保留。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('返回'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('终止任务'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || batchId != _batch?.id) return;
    }
    _poll?.cancel();
    setState(() => _commandPending = true);
    try {
      final batch = await widget.api
          .webDAVHlsBatch(widget.sourceId, action: action, batchId: batchId)
          .timeout(const Duration(seconds: 12));
      if (mounted) {
        setState(() {
          _batch = batch;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is HttpException ? error.message : '无法更新全量任务';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _commandPending = false);
        _schedule();
      }
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final records = _records ?? const <WebDavHlsStatus>[];
    final query = _search.text.trim().toLowerCase();
    final active = <WebDavHlsStatus>[];
    final failed = <WebDavHlsStatus>[];
    final completed = <WebDavHlsStatus>[];
    final other = <WebDavHlsStatus>[];
    for (final record in records) {
      if (query.isNotEmpty && !record.path.toLowerCase().contains(query)) {
        continue;
      }
      if (record.pending) {
        active.add(record);
      } else if (record.failed) {
        failed.add(record);
      } else if (record.ready) {
        completed.add(record);
      } else {
        other.add(record);
      }
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('HLS 转码记录'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _loading || _commandPending
                ? null
                : () => unawaited(_load()),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _records == null && _batch == null && _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(16),
                children: [
                  Text(
                    widget.sourceName,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  if (_error case final error?)
                    _sourceStatus(context, error, error: true),
                  if (_batchSupported)
                    _WebDavHlsBatchCard(
                      batch: _batch,
                      busy: _commandPending || _loading,
                      onCommand: _command,
                    ),
                  const SizedBox(height: 16),
                  if (records.isNotEmpty)
                    TextField(
                      controller: _search,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        hintText: '搜索文件名或路径',
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: _search.text.isEmpty
                            ? null
                            : IconButton(
                                tooltip: '清空搜索',
                                onPressed: () => setState(_search.clear),
                                icon: const Icon(Icons.clear),
                              ),
                      ),
                    ),
                  if (_records?.isEmpty == true) const Text('暂无单项转码记录。'),
                  if (query.isNotEmpty &&
                      active.isEmpty &&
                      failed.isEmpty &&
                      completed.isEmpty &&
                      other.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: Text('没有匹配的转码记录。'),
                    ),
                  for (final (title, icon, entries, expanded) in [
                    ('进行中', Icons.hourglass_top, active, true),
                    ('转码失败', Icons.error_outline, failed, true),
                    ('已完成', Icons.check_circle_outline, completed, false),
                    ('其他记录', Icons.history, other, false),
                  ])
                    if (entries.isNotEmpty)
                      _WebDavHlsRecordGroup(
                        key: ValueKey(title),
                        title: title,
                        icon: icon,
                        records: entries,
                        initiallyExpanded: expanded,
                        query: query,
                      ),
                ],
              ),
            ),
    );
  }
}

class _WebDavHlsRecordGroup extends StatefulWidget {
  const _WebDavHlsRecordGroup({
    required this.title,
    required this.icon,
    required this.records,
    required this.initiallyExpanded,
    required this.query,
    super.key,
  });

  final String title;
  final IconData icon;
  final List<WebDavHlsStatus> records;
  final bool initiallyExpanded;
  final String query;

  @override
  State<_WebDavHlsRecordGroup> createState() => _WebDavHlsRecordGroupState();
}

class _WebDavHlsRecordGroupState extends State<_WebDavHlsRecordGroup> {
  static const _pageSize = 20;
  late bool _expanded = widget.query.isNotEmpty || widget.initiallyExpanded;
  int _visible = _pageSize;

  @override
  void didUpdateWidget(covariant _WebDavHlsRecordGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.query != widget.query) {
      _visible = _pageSize;
      _expanded = widget.query.isNotEmpty || widget.initiallyExpanded;
    }
  }

  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.only(top: 10),
    clipBehavior: Clip.antiAlias,
    child: Column(
      children: [
        ListTile(
          leading: Icon(widget.icon),
          title: Text('${widget.title} · ${widget.records.length}'),
          trailing: Icon(_expanded ? Icons.expand_less : Icons.expand_more),
          onTap: () => setState(() {
            _expanded = !_expanded;
            if (!_expanded) _visible = _pageSize;
          }),
        ),
        if (_expanded) ...[
          for (final record in widget.records.take(_visible)) ...[
            const Divider(height: 1, indent: 16, endIndent: 16),
            _recordRow(context, record),
          ],
          if (widget.records.length > _visible)
            TextButton(
              onPressed: () => setState(() => _visible += _pageSize),
              child: Text('加载更多（剩余 ${widget.records.length - _visible} 条）'),
            ),
        ],
      ],
    ),
  );

  Widget _recordRow(BuildContext context, WebDavHlsStatus record) {
    final theme = Theme.of(context);
    final pathParts = record.path.split('/');
    return ListTile(
      title: Text(pathParts.last, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          if (pathParts.length > 1)
            Text(
              pathParts.take(pathParts.length - 1).join('/'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          Text('${record.detail} · ${record.segmentCount} 个分片'),
          if (record.pending) LinearProgressIndicator(value: record.progress),
          if (record.error case final error? when error.isNotEmpty)
            Text(error, style: TextStyle(color: theme.colorScheme.error)),
        ],
      ),
    );
  }
}

class _WebDavHlsBatchCard extends StatelessWidget {
  const _WebDavHlsBatchCard({
    required this.batch,
    required this.busy,
    required this.onCommand,
  });

  final WebDavHlsBatch? batch;
  final bool busy;
  final Future<void> Function(String) onCommand;

  @override
  Widget build(BuildContext context) {
    final task = batch;
    final processed = (task?.succeeded ?? 0) + (task?.failed ?? 0);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Text('全量 HLS', style: Theme.of(context).textTheme.titleMedium),
            if (task != null) ...[
              Text(task.label),
              if (task.scanning) ...[
                const LinearProgressIndicator(),
                Text('已检查 ${task.directories} 个目录 · ${task.videos} 个视频'),
                Text('已发现 ${task.total + task.skipped} 个视频缺少 HLS'),
              ] else ...[
                Text('${task.videos} 个视频 · ${task.reused} 个已有 HLS'),
                Text(
                  '${task.total + task.skipped} 个缺少有效 HLS · ${task.total} 个可转换 · 跳过 ${task.skipped} 个',
                ),
                if (task.status != 'ready' && task.total > 0) ...[
                  LinearProgressIndicator(value: processed / task.total),
                  Text(
                    '已处理 $processed / ${task.total} · 成功 ${task.succeeded} · 失败 ${task.failed}',
                  ),
                  if (task.cancelled > 0) Text('${task.cancelled} 个已取消'),
                ],
                for (final reason in task.skipReasons) Text(reason),
              ],
              if (task.current case final record?) ...[
                Text(record.path, maxLines: 2, overflow: TextOverflow.ellipsis),
                Text('${record.detail} · ${record.segmentCount} 个分片'),
                LinearProgressIndicator(value: record.progress),
              ],
              if (task.error case final error? when error.isNotEmpty)
                Text(error),
              if (task.failures.isNotEmpty)
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text(
                    task.failed > task.failures.length
                        ? '查看前 ${task.failures.length} 条失败原因'
                        : '查看失败原因',
                  ),
                  children: [
                    for (final failure in task.failures)
                      ListTile(title: Text(failure)),
                  ],
                ),
            ],
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                if (task == null || task.canScanAgain)
                  FilledButton(
                    onPressed: busy ? null : () => onCommand('scan'),
                    child: const Text('全量扫描'),
                  ),
                if (task?.status == 'ready')
                  FilledButton(
                    onPressed: busy || task!.total == 0
                        ? null
                        : () => onCommand('start'),
                    child: const Text('开始转码'),
                  ),
                if (task?.status == 'running')
                  OutlinedButton(
                    onPressed: busy ? null : () => onCommand('pause'),
                    child: const Text('暂停'),
                  ),
                if (task?.status == 'pausing' || task?.status == 'paused')
                  FilledButton(
                    onPressed: busy ? null : () => onCommand('resume'),
                    child: const Text('继续'),
                  ),
                if (task != null && !task.canScanAgain)
                  TextButton(
                    style: TextButton.styleFrom(
                      foregroundColor: Theme.of(context).colorScheme.error,
                    ),
                    onPressed: busy ? null : () => onCommand('cancel'),
                    child: const Text('终止任务'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AddWebDavSourcePage extends StatefulWidget {
  const _AddWebDavSourcePage({required this.api});

  final ClaraApi api;

  @override
  State<_AddWebDavSourcePage> createState() => _AddWebDavSourcePageState();
}

class _AddWebDavSourcePageState extends State<_AddWebDavSourcePage> {
  final _name = TextEditingController();
  final _address = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _root = TextEditingController(text: '/');

  bool _previewEnabled = false;
  int _scanHours = 6;
  bool _testing = false;
  bool _saving = false;
  String? _feedback;
  bool _feedbackError = false;

  bool get _busy => _testing || _saving;

  @override
  void dispose() {
    for (final controller in [_name, _address, _username, _password, _root]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _submit({required bool save}) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _testing = !save;
      _saving = save;
      _feedback = null;
      _feedbackError = false;
    });
    try {
      final root = _root.text.trim();
      final result = await widget.api.instanceAdminJson(
        'POST',
        save ? '/integrations/webdav' : '/integrations/webdav/test',
        body: {
          'name': _name.text.trim(),
          'baseUrl': _address.text.trim(),
          'rootPath': root.isEmpty ? '/' : root,
          'username': _username.text.trim(),
          'password': _password.text,
          'previewEnabled': _previewEnabled,
          'scanHours': _scanHours,
        },
      );
      if (!mounted) return;
      if (save) {
        Navigator.of(context).pop(result);
      } else {
        setState(() => _feedback = '连接成功，可以读取授权目录。');
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _feedback = error is HttpException ? error.message : '无法完成请求，请检查实例连接。';
        _feedbackError = true;
      });
    } finally {
      if (mounted) {
        setState(() {
          _testing = false;
          _saving = false;
        });
      }
    }
  }

  void _clearFeedback() {
    if (_feedback != null) setState(() => _feedback = null);
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    String? hint,
    bool secret = false,
    TextInputType? keyboardType,
  }) => TextField(
    controller: controller,
    enabled: !_busy,
    obscureText: secret,
    enableSuggestions: !secret,
    autocorrect: keyboardType != TextInputType.url && !secret,
    keyboardType: keyboardType,
    onChanged: (_) => _clearFeedback(),
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      border: const OutlineInputBorder(),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_saving,
      child: Scaffold(
        appBar: AppBar(title: const Text('添加 WebDAV 来源')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 600),
              child: Column(
                children: [
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 14,
                          children: [
                            _field('显示名称', _name, hint: '家庭 NAS'),
                            _field(
                              'WebDAV 地址',
                              _address,
                              hint: 'https://nas.example/dav',
                              keyboardType: TextInputType.url,
                            ),
                            _field('账号', _username),
                            _field('密码', _password, secret: true),
                            Text(
                              '密码加密保存在实例中。',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                            Card(
                              margin: EdgeInsets.zero,
                              clipBehavior: Clip.antiAlias,
                              child: ExpansionTile(
                                title: const Text('更多设置'),
                                shape: const Border(),
                                collapsedShape: const Border(),
                                childrenPadding: const EdgeInsets.fromLTRB(
                                  16,
                                  6,
                                  16,
                                  12,
                                ),
                                children: [
                                  _field('授权根目录', _root),
                                  SwitchListTile(
                                    contentPadding: EdgeInsets.zero,
                                    title: const Text('生成预览缓存'),
                                    subtitle: const Text(
                                      '定时生成照片缩略图、视频封面和 HLS 分片。',
                                    ),
                                    value: _previewEnabled,
                                    onChanged: _busy
                                        ? null
                                        : (value) => setState(() {
                                            _previewEnabled = value;
                                            _feedback = null;
                                          }),
                                  ),
                                  if (_previewEnabled)
                                    DropdownButtonFormField<int>(
                                      initialValue: _scanHours,
                                      isExpanded: true,
                                      decoration: const InputDecoration(
                                        labelText: '预览扫描频率',
                                      ),
                                      items: [
                                        for (final hours in [1, 6, 24])
                                          DropdownMenuItem(
                                            value: hours,
                                            child: Text('每 $hours 小时'),
                                          ),
                                      ],
                                      onChanged: _busy
                                          ? null
                                          : (value) => setState(() {
                                              _scanHours = value ?? 6;
                                              _feedback = null;
                                            }),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 6,
                      children: [
                        if (_busy) const LinearProgressIndicator(),
                        if (_feedback case final feedback?)
                          _sourceStatus(
                            context,
                            feedback,
                            error: _feedbackError,
                          ),
                        OverflowBar(
                          alignment: MainAxisAlignment.end,
                          spacing: 8,
                          overflowSpacing: 8,
                          children: [
                            OutlinedButton(
                              onPressed: _busy
                                  ? null
                                  : () => _submit(save: false),
                              child: Text(_testing ? '测试中…' : '测试只读连接'),
                            ),
                            FilledButton(
                              onPressed: _busy
                                  ? null
                                  : () => _submit(save: true),
                              child: Text(_saving ? '保存中…' : '保存来源'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
