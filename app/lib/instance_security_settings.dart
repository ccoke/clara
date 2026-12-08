import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';

const _results = {
  'success': '登录成功',
  'invalid_credentials': '凭证校验失败',
  'captcha_failed': '滑块未通过',
  'ip_banned': 'IP 已封禁',
  'ip_not_allowed': '来源不在允许列表',
  'rate_limited': '尝试过多',
  'mfa_failed': '二次验证失败',
};

const _clients = {'app': 'App', 'web': 'Web', 'unknown': '未知'};

typedef _Filters = ({
  DateTimeRange dates,
  String account,
  String ip,
  String result,
  String client,
});

class InstanceSecuritySettings extends StatefulWidget {
  const InstanceSecuritySettings({super.key, required this.api});

  final ClaraApi api;

  @override
  State<InstanceSecuritySettings> createState() =>
      _InstanceSecuritySettingsState();
}

class _InstanceSecuritySettingsState extends State<InstanceSecuritySettings>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  String? _instanceName;
  late _Filters _filters = _defaultFilters();
  List<Map<String, dynamic>> _events = [];
  String? _cursor;
  String? _eventsError;
  bool _loadingEvents = false;

  Map<String, dynamic>? _source;
  Map<String, dynamic>? _policy;
  List<Map<String, dynamic>> _bans = [];
  String? _policyError;
  String? _bansError;
  bool _loadingPolicy = false;
  bool _loadingBans = false;
  bool _writing = false;
  bool _accessLost = false;
  bool _policyConflict = false;

  final _policyForm = GlobalKey<FormState>();
  final _threshold = TextEditingController();
  final _window = TextEditingController();
  final _duration = TextEditingController();

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this)..addListener(_tabChanged);
    unawaited(_readInstance());
    unawaited(_readEvents());
  }

  @override
  void dispose() {
    _tabs.dispose();
    _threshold.dispose();
    _window.dispose();
    _duration.dispose();
    super.dispose();
  }

  void _tabChanged() {
    if (_tabs.index == 1 && _policy == null && _policyError == null) {
      unawaited(_readPolicy());
    }
  }

  Future<void> _readInstance() async {
    try {
      final info = await widget.api.instance().timeout(
        const Duration(seconds: 15),
      );
      if (mounted) setState(() => _instanceName = info['name'] as String?);
    } catch (_) {
      // The connection address remains available when discovery fails.
    }
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String endpoint, {
    Object? body,
  }) => widget.api
      .instanceAdminJson(method, '/security$endpoint', body: body)
      .timeout(const Duration(seconds: 15));

  Future<void> _readEvents({bool more = false}) async {
    if (_loadingEvents || _accessLost) return;
    setState(() {
      _loadingEvents = true;
      _eventsError = null;
      if (!more) {
        _events = [];
        _cursor = null;
      }
    });
    final dates = _filters.dates;
    final end = DateTime(dates.end.year, dates.end.month, dates.end.day + 1);
    final query = Uri(
      queryParameters: {
        'start': dates.start.toUtc().toIso8601String(),
        'end': end.toUtc().toIso8601String(),
        if (_filters.account.isNotEmpty) 'account': _filters.account,
        if (_filters.ip.isNotEmpty) 'ip': _filters.ip,
        if (_filters.result.isNotEmpty) 'result': _filters.result,
        if (_filters.client.isNotEmpty) 'client': _filters.client,
        if (more && _cursor != null) 'cursor': _cursor!,
      },
    ).query;
    try {
      final data = await _request('GET', '/login-events?$query');
      if (!mounted || _accessLost) return;
      final cursor = data['nextCursor'] as String?;
      setState(() {
        _events = [..._events, ..._rows(data['items'])];
        _cursor = cursor == null || cursor.isEmpty ? null : cursor;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _handleReadAccess(error);
        _eventsError = _securityError(error, '连接实例后查看登录记录。');
      });
    } finally {
      if (mounted) setState(() => _loadingEvents = false);
    }
  }

  Future<void> _readPolicy({bool sourceOnly = false}) async {
    if (_loadingPolicy || _writing || _accessLost) return;
    setState(() {
      _loadingPolicy = true;
      _policyError = null;
    });
    try {
      if (sourceOnly) {
        final source = await _request('GET', '/source');
        if (mounted && !_accessLost) setState(() => _source = source);
        return;
      }
      final [source, policy, bans] = await Future.wait([
        _request('GET', '/source'),
        _request('GET', '/ip-policy'),
        _request('GET', '/ip-bans'),
      ]);
      if (!mounted || _accessLost) return;
      setState(() {
        _source = source;
        _setPolicy(policy);
        _bans = _rows(bans['items']);
        _bansError = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _handleReadAccess(error);
        if (sourceOnly) _source = null;
        _policyError = _securityError(
          error,
          sourceOnly ? '无法连接实例检测来源，请检查当前网络后重试。' : '无法连接实例读取 IP 限制，请检查当前网络后重试。',
        );
      });
    } finally {
      if (mounted) setState(() => _loadingPolicy = false);
    }
  }

  void _setPolicy(Map<String, dynamic> policy) {
    _policy = policy;
    _policyConflict = false;
    _threshold.text = '${policy['threshold'] ?? 8}';
    _window.text = '${policy['windowMinutes'] ?? 15}';
    _duration.text = '${policy['banMinutes'] ?? 15}';
  }

  void _handleReadAccess(Object error) {
    if (error is ClaraApiException &&
        (error.statusCode == 401 || error.statusCode == 403)) {
      _events = [];
      _cursor = null;
      _source = null;
      _policy = null;
      _bans = [];
      _accessLost = true;
    }
  }

  Future<void> _editFilters() async {
    final filters = await showDialog<_Filters>(
      context: context,
      builder: (_) => _FilterDialog(initial: _filters),
    );
    if (!mounted || filters == null || _accessLost) return;
    setState(() => _filters = filters);
    await _readEvents();
  }

  Future<bool> _write(
    String method,
    String path, {
    Object? body,
    required String success,
  }) async {
    if (_writing || _accessLost) return false;
    setState(() => _writing = true);
    try {
      Map<String, dynamic> response;
      try {
        response = await _request(method, path, body: body);
      } on ClaraApiException catch (error) {
        if (error.data?['code'] != 'reauth_required') rethrow;
        if (!mounted) return false;
        final password = await _password();
        if (!mounted || password == null) return false;
        await _request('POST', '/reauth', body: {'password': password});
        if (!mounted || _accessLost) return false;
        response = await _request(method, path, body: body);
      }
      if (!mounted || _accessLost) return false;
      if (path == '/ip-policy' && response.containsKey('version')) {
        setState(() => _setPolicy(response));
      }
      _notice(success);
      return true;
    } catch (error) {
      if (mounted) {
        if (error is ClaraApiException && error.statusCode == 401) {
          setState(() => _handleReadAccess(error));
        }
        if (error is ClaraApiException &&
            error.data?['code'] == 'policy_conflict') {
          setState(() => _policyConflict = true);
        }
        _notice(_securityError(error, '未能确认操作结果，请重新检查实例设置。'));
      }
      return false;
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  Future<String?> _password() => showDialog<String>(
    context: context,
    builder: (context) {
      var password = '';
      return AlertDialog(
        title: const Text('重新验证身份'),
        content: TextField(
          autofocus: true,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: const InputDecoration(labelText: '当前账号密码'),
          onChanged: (value) => password = value,
          onSubmitted: (value) {
            if (value.isNotEmpty) Navigator.pop(context, value);
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (password.isNotEmpty) Navigator.pop(context, password);
            },
            child: const Text('验证'),
          ),
        ],
      );
    },
  );

  Future<void> _refreshBans() async {
    if (_loadingBans || _accessLost) return;
    setState(() {
      _loadingBans = true;
      _bansError = null;
    });
    try {
      final result = await _request('GET', '/ip-bans');
      if (mounted && !_accessLost) {
        setState(() => _bans = _rows(result['items']));
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _handleReadAccess(error);
        _bansError = _securityError(error, '无法刷新已封禁 IP，请重试。');
      });
    } finally {
      if (mounted) setState(() => _loadingBans = false);
    }
  }

  void _notice(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _showEvent(Map<String, dynamic> event) async {
    final ip = event['ip']?.toString() ?? '';
    final ban = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_result(event)),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('时间  ${_formatTime(event['at'], withZone: true)}'),
              Text('账号  ${_account(event)}'),
              Text('来源 IP  ${ip.isEmpty ? '—' : ip}'),
              Text('客户端  ${_clients[event['client']] ?? '未知'}'),
              if (event['reason'] case final String reason
                  when reason.isNotEmpty)
                Text('原因  $reason'),
              if (event['count'] case final num count when count > 1)
                Text('汇总次数  $count'),
            ],
          ),
        ),
        actions: [
          if (_validAddress(ip))
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: ip));
                if (mounted) _notice('IP 已复制');
              },
              child: const Text('复制 IP'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          if (_validAddress(ip))
            FilledButton.tonal(
              onPressed: _writing ? null : () => Navigator.pop(context, true),
              child: const Text('封禁此 IP'),
            ),
        ],
      ),
    );
    if (mounted && ban == true) await _ban(initialIp: ip);
  }

  Future<void> _ban({String initialIp = ''}) async {
    if (_source?['verified'] != true) await _readPolicy(sourceOnly: true);
    if (!mounted || _accessLost) return;
    if (_source?['verified'] != true) {
      _notice('请先核对服务器识别到的来源 IP。');
      return;
    }
    final body = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _RuleDialog(
        title: '封禁 IP',
        initialAddress: initialIp,
        currentIp: _source?['ip'] as String?,
        ban: true,
      ),
    );
    if (!mounted || body == null) return;
    if (await _write('POST', '/ip-bans', body: body, success: 'IP 已封禁')) {
      if (mounted) await _refreshBans();
    }
  }

  Future<void> _unban(Map<String, dynamic> ban) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('解除 IP 封禁'),
        content: Text('${ban['ip']} 将可以按当前登录规则重新尝试登录。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('解除封禁'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final id = Uri.encodeComponent('${ban['id']}');
    if (await _write('DELETE', '/ip-bans/$id', success: '封禁已解除')) {
      if (mounted) await _refreshBans();
    }
  }

  Future<void> _editRule(int? index, {String? address}) async {
    final rules = _rows(_policy?['allowlist']);
    final rule = index == null ? null : rules[index];
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _RuleDialog(
        title: index == null ? '添加允许地址' : '编辑允许地址',
        initialAddress: address ?? rule?['cidr'] as String? ?? '',
        initialNote: rule?['note'] as String? ?? '',
      ),
    );
    if (!mounted || result == null || _policy == null) return;
    if (index == null) {
      rules.add(result);
    } else {
      rules[index] = result;
    }
    setState(() => _policy!['allowlist'] = rules);
  }

  void _removeRule(int index) => setState(() {
    _policy!['allowlist'] = _rows(_policy!['allowlist'])..removeAt(index);
  });

  Future<void> _savePolicy() async {
    if (!_policyForm.currentState!.validate()) return;
    final policy = _policy!;
    final allowlisted = policy['allowlistEnabled'] == true;
    final automatic = policy['autoBanEnabled'] == true;
    if ((allowlisted || automatic) && _source?['verified'] != true) {
      _notice('请先核对服务器识别到的来源 IP。');
      return;
    }
    if (allowlisted) {
      if (_rows(policy['allowlist']).isEmpty) {
        _notice('请先添加至少一个允许地址。');
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('确认登录允许列表'),
          content: Text(
            '当前来源 IP 为 ${_source?['ip']}。规则对当前实例的新登录生效。'
            '切换 Wi-Fi 或移动网络后，可能需要从允许的网络重新登录。'
            '如果无法登录，可在实例主机上恢复访问。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('保存规则'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
    }
    final success = await _write(
      'PUT',
      '/ip-policy',
      body: {
        ...policy,
        'threshold': int.parse(_threshold.text.trim()),
        'windowMinutes': int.parse(_window.text.trim()),
        'banMinutes': int.parse(_duration.text.trim()),
      },
      success: '登录规则已保存',
    );
    if (success && mounted) await _readPolicy();
  }

  Future<void> _showCurrentPolicy() async {
    setState(() => _loadingPolicy = true);
    try {
      final published = await _request('GET', '/ip-policy');
      if (!mounted || _accessLost) return;
      final rules = _rows(published['allowlist']);
      final allowlisted = published['allowlistEnabled'] == true;
      final automatic = published['autoBanEnabled'] == true;
      final useLatest = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('已生效的规则'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('允许列表：${allowlisted ? '开启' : '关闭'}'),
                for (final rule in rules)
                  Text(
                    [rule['cidr'], rule['note']]
                        .where((value) => value != null && value != '')
                        .join(' · '),
                  ),
                Text('自动封禁：${automatic ? '开启' : '关闭'}'),
                Text(
                  '${published['windowMinutes']} 分钟内失败 ${published['threshold']} 次，'
                  '封禁 ${published['banMinutes']} 分钟。',
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('保留我的草稿'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('载入已生效规则'),
            ),
          ],
        ),
      );
      if (!mounted || _accessLost || useLatest == null) return;
      setState(() {
        if (useLatest) {
          _setPolicy(published);
        } else {
          _policy!['version'] = published['version'];
          _policyConflict = false;
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _handleReadAccess(error));
      _notice(_securityError(error, '无法载入已生效的规则，请重试。'));
    } finally {
      if (mounted) setState(() => _loadingPolicy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_accessLost) {
      return const Center(child: Text('请使用实例管理员账号访问登录安全。'));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_instanceName case final name?)
                Text(name, style: Theme.of(context).textTheme.titleSmall),
              Text(widget.api.baseUrl),
            ],
          ),
        ),
        TabBar(
          controller: _tabs,
          tabs: const [
            Tab(text: '登录记录'),
            Tab(text: 'IP 限制'),
          ],
        ),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [_buildEvents(context), _buildPolicy(context)],
          ),
        ),
      ],
    );
  }

  Widget _buildEvents(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    final start = localizations.formatCompactDate(_filters.dates.start);
    final end = localizations.formatCompactDate(_filters.dates.end);
    final filterLabels = [
      _filters.account,
      _filters.ip,
      _results[_filters.result] ?? '',
      _clients[_filters.client] ?? '',
    ].where((label) => label.isNotEmpty);
    return ListView(
      key: const PageStorageKey('login-security-events'),
      padding: const EdgeInsets.all(16),
      children: [
        Wrap(
          children: [
            OutlinedButton.icon(
              onPressed: _loadingEvents ? null : _editFilters,
              icon: const Icon(Icons.filter_list),
              label: const Text('筛选'),
            ),
            const SizedBox(width: 8),
            IconButton(
              onPressed: _loadingEvents ? null : _readEvents,
              icon: const Icon(Icons.refresh),
              tooltip: '刷新登录记录',
            ),
          ],
        ),
        Text('$start – $end（本地时间）'),
        if (filterLabels.isNotEmpty) Text(filterLabels.join(' · ')),
        const SizedBox(height: 12),
        if (_events.isNotEmpty)
          Card(
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (final (index, event) in _events.indexed) ...[
                  if (index > 0) const Divider(height: 1),
                  ListTile(
                    title: Text('${_account(event)} · ${_result(event)}'),
                    subtitle: Text(
                      '${_formatTime(event['at'])} · ${event['ip'] ?? '—'}',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _showEvent(event),
                  ),
                ],
              ],
            ),
          ),
        if (_eventsError case final error?)
          _Retry(
            message: error,
            onRetry: () => _readEvents(more: _cursor != null),
          )
        else if (!_loadingEvents && _events.isEmpty)
          Text(
            filterLabels.isEmpty && _filters.dates == _defaultFilters().dates
                ? '暂无登录记录'
                : '没有符合筛选条件的记录',
          )
        else if (!_loadingEvents && _cursor != null)
          TextButton(
            onPressed: () => _readEvents(more: true),
            child: const Text('加载更多'),
          ),
        if (_loadingEvents) const LinearProgressIndicator(),
      ],
    );
  }

  Widget _buildPolicy(BuildContext context) {
    final policy = _policy;
    final source = _source;
    final currentIp = source?['ip'] as String? ?? '';
    final verified = source?['verified'] == true;
    final allowlisted = policy?['allowlistEnabled'] == true;
    final automatic = policy?['autoBanEnabled'] == true;
    final rules = _rows(policy?['allowlist']);
    final busy = _loadingPolicy || _writing;
    final mode = switch (source?['mode']) {
      'direct' => '直连',
      'trusted_proxy' => '可信反代',
      _ when source != null => '来源未确认',
      _ when _loadingPolicy => '正在检测来源…',
      _ => '来源检测失败',
    };
    return ListView(
      key: const PageStorageKey('login-security-policy'),
      padding: const EdgeInsets.all(16),
      children: [
        if (policy == null && _policyError != null)
          _Retry(message: _policyError!, onRetry: _readPolicy),
        if (busy) const LinearProgressIndicator(),
        if (policy != null) ...[
          _Section(
            title: '当前来源',
            children: [
              if (currentIp.isNotEmpty) SelectableText(currentIp),
              Text(mode),
              if (_policyError case final error?)
                Semantics(liveRegion: true, child: Text(error))
              else if (source != null && !verified)
                const Text('启用 IP 限制前，请核对代理配置和登录来源。'),
              TextButton(
                onPressed: busy ? null : () => _readPolicy(sourceOnly: true),
                child: const Text('重新检测'),
              ),
              const Divider(),
              ExpansionTile(
                key: const PageStorageKey('login-security-recovery'),
                tilePadding: EdgeInsets.zero,
                title: const Text('无法登录时恢复访问'),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('如果 IP 限制导致管理员无法登录，请在实例主机的 Compose 目录中执行对应命令。'),
                  const SizedBox(height: 12),
                  for (final (label, command) in const [
                    (
                      '关闭允许列表',
                      'docker compose exec clara /app/clara security disable-allowlist',
                    ),
                    (
                      '停用自动封禁',
                      'docker compose exec clara /app/clara security disable-auto-ban',
                    ),
                    (
                      '解除指定 IP 的封禁',
                      'docker compose exec clara /app/clara security unban <IP>',
                    ),
                  ])
                    _RecoveryCommand(label: label, command: command),
                  const Text('解封时，把 <IP> 替换为要解除封禁的地址。'),
                ],
              ),
            ],
          ),
          _Section(
            title: '允许列表',
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('仅允许列表内的 IP 登录'),
                subtitle: const Text('适用于当前实例的新登录。'),
                value: allowlisted,
                onChanged: busy || (!verified && !allowlisted)
                    ? null
                    : (value) {
                        setState(() => policy['allowlistEnabled'] = value);
                      },
              ),
              for (final (index, rule) in rules.indexed)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('${rule['cidr']}'),
                  subtitle: switch (rule['note']) {
                    final String note when note.isNotEmpty => Text(note),
                    _ => null,
                  },
                  onTap: busy ? null : () => _editRule(index),
                  trailing: IconButton(
                    onPressed: busy ? null : () => _removeRule(index),
                    icon: const Icon(Icons.delete_outline),
                    tooltip: '移除 ${rule['cidr']}',
                  ),
                ),
              Wrap(
                spacing: 8,
                children: [
                  OutlinedButton(
                    onPressed: busy ? null : () => _editRule(null),
                    child: const Text('添加地址'),
                  ),
                  if (verified && _validAddress(currentIp))
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => _editRule(null, address: currentIp),
                      child: const Text('添加当前 IP'),
                    ),
                ],
              ),
            ],
          ),
          _Section(
            title: '自动临时封禁',
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('密码多次错误时封禁来源 IP'),
                subtitle: const Text('统计窗口内，密码失败达到设定次数后封禁该 IP。'),
                value: automatic,
                onChanged: busy || (!verified && !automatic)
                    ? null
                    : (value) {
                        setState(() => policy['autoBanEnabled'] = value);
                      },
              ),
              if (!verified && !automatic)
                _Retry(
                  message: source == null
                      ? '成功检测来源后才可启用。'
                      : '确认登录来源后才可启用。请检查实例的可信反代设置，再重新检测。',
                  onRetry: busy ? null : () => _readPolicy(sourceOnly: true),
                  label: '重新检测来源',
                ),
              const SizedBox(height: 8),
              Form(
                key: _policyForm,
                child: Column(
                  children: [
                    _numberField(_threshold, '失败次数', busy, 20),
                    const SizedBox(height: 12),
                    _numberField(_window, '统计窗口（分钟）', busy, 60),
                    const SizedBox(height: 12),
                    _numberField(_duration, '封禁时长（分钟）', busy, 1440),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              if (_policyConflict)
                _Retry(
                  message: '其他设备已更新规则。先查看已生效的规则，再保存草稿。',
                  onRetry: _showCurrentPolicy,
                  label: '查看已生效规则',
                ),
              FilledButton(
                onPressed: busy || _policyConflict ? null : _savePolicy,
                child: const Text('保存规则'),
              ),
            ],
          ),
          _Section(
            title: '已封禁 IP',
            children: [
              if (_loadingBans) const LinearProgressIndicator(),
              if (_bansError case final error?)
                Semantics(liveRegion: true, child: Text(error)),
              if (_bans.isEmpty && !_loadingBans && _bansError == null)
                const Text('当前没有封禁 IP'),
              for (final ban in _bans)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('${ban['ip']}'),
                  subtitle: Text(
                    '${ban['reason'] ?? '封禁'}\n'
                    '${_formatTime(ban['createdAt'])} 至 ${_formatTime(ban['expiresAt'])}',
                  ),
                  trailing: TextButton(
                    onPressed: busy || _loadingBans ? null : () => _unban(ban),
                    child: const Text('解封'),
                  ),
                ),
              Wrap(
                spacing: 8,
                children: [
                  OutlinedButton(
                    onPressed: busy || _loadingBans || !verified ? null : _ban,
                    child: const Text('手动封禁'),
                  ),
                  TextButton(
                    onPressed: busy || _loadingBans ? null : _refreshBans,
                    child: const Text('刷新已封禁 IP'),
                  ),
                ],
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _numberField(
    TextEditingController controller,
    String label,
    bool disabled,
    int maximum,
  ) {
    final theme = Theme.of(context);
    final range = '1–$maximum';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          controller: controller,
          enabled: !disabled,
          decoration: InputDecoration(
            labelText: label,
            filled: false,
            border: const OutlineInputBorder(),
          ),
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          validator: (value) {
            final number = int.tryParse(value ?? '');
            return number == null || number < 1 || number > maximum
                ? '请输入 $range 的整数'
                : null;
          },
        ),
        Padding(
          padding: const EdgeInsetsDirectional.only(start: 12, top: 6),
          child: Text(
            '范围 $range',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

class _FilterDialog extends StatefulWidget {
  const _FilterDialog({required this.initial});

  final _Filters initial;

  @override
  State<_FilterDialog> createState() => _FilterDialogState();
}

class _FilterDialogState extends State<_FilterDialog> {
  final _form = GlobalKey<FormState>();
  late var _dates = widget.initial.dates;
  late var _account = widget.initial.account;
  late var _ip = widget.initial.ip;
  late var _result = widget.initial.result;
  late var _client = widget.initial.client;

  Future<void> _pickDates() async {
    final today = DateUtils.dateOnly(DateTime.now());
    final dates = await showDateRangePicker(
      context: context,
      firstDate: DateTime(today.year, today.month, today.day - 89),
      lastDate: today,
      initialDateRange: _dates,
    );
    if (mounted && dates != null) setState(() => _dates = dates);
  }

  void _apply() {
    if (!_form.currentState!.validate()) return;
    Navigator.pop(context, (
      dates: _dates,
      account: _account.trim(),
      ip: _ip.trim(),
      result: _result,
      client: _client,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final locale = MaterialLocalizations.of(context);
    return AlertDialog(
      title: const Text('筛选登录记录'),
      content: SingleChildScrollView(
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              OutlinedButton.icon(
                onPressed: _pickDates,
                icon: const Icon(Icons.date_range),
                label: Text(
                  '${locale.formatCompactDate(_dates.start)} – '
                  '${locale.formatCompactDate(_dates.end)}',
                ),
              ),
              TextFormField(
                initialValue: _account,
                decoration: const InputDecoration(labelText: '账号'),
                onChanged: (value) => _account = value,
              ),
              TextFormField(
                initialValue: _ip,
                decoration: const InputDecoration(labelText: '来源 IP'),
                onChanged: (value) => _ip = value,
                validator: (value) {
                  final ip = value?.trim() ?? '';
                  return ip.isEmpty || _validAddress(ip) ? null : '请输入有效 IP 地址';
                },
              ),
              _filterOption(
                '登录结果',
                _result,
                _results,
                (value) => _result = value,
              ),
              _filterOption(
                '客户端',
                _client,
                _clients,
                (value) => _client = value,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, _defaultFilters()),
          child: const Text('清除筛选'),
        ),
        FilledButton(onPressed: _apply, child: const Text('应用筛选')),
      ],
    );
  }

  Widget _filterOption(
    String label,
    String current,
    Map<String, String> choices,
    ValueChanged<String> change,
  ) => DropdownButtonFormField<String>(
    initialValue: current,
    isExpanded: true,
    decoration: InputDecoration(labelText: label),
    items: [
      const DropdownMenuItem(value: '', child: Text('全部')),
      for (final choice in choices.entries)
        DropdownMenuItem(value: choice.key, child: Text(choice.value)),
    ],
    onChanged: (value) => change(value ?? ''),
  );
}

class _RuleDialog extends StatefulWidget {
  const _RuleDialog({
    required this.title,
    required this.initialAddress,
    this.initialNote = '',
    this.currentIp,
    this.ban = false,
  });

  final String title;
  final String initialAddress;
  final String initialNote;
  final String? currentIp;
  final bool ban;

  @override
  State<_RuleDialog> createState() => _RuleDialogState();
}

class _RuleDialogState extends State<_RuleDialog> {
  final _form = GlobalKey<FormState>();
  late var _address = widget.initialAddress;
  late var _note = widget.initialNote;
  int _minutes = 60;

  void _apply() {
    if (!_form.currentState!.validate()) return;
    if (widget.ban) {
      Navigator.pop(context, {
        'ip': _address.trim(),
        'durationMinutes': _minutes,
      });
    } else {
      Navigator.pop(context, {'cidr': _address.trim(), 'note': _note.trim()});
    }
  }

  String? _validateAddress(String? input) {
    final value = input?.trim() ?? '';
    if (widget.ban) {
      if (!_validAddress(value)) return '请输入单个 IPv4 或 IPv6 地址';
      if (value == widget.currentIp) return '无法封禁当前访问 IP';
      return null;
    }
    final parts = value.split('/');
    if (!_validAddress(parts.first) || parts.length > 2) {
      return '请输入有效的 IP 地址或网段';
    }
    if (parts.length == 2) {
      final prefix = int.tryParse(parts.last);
      final maximum = parts.first.contains(':') ? 128 : 32;
      if (prefix == null || prefix < 0 || prefix > maximum) {
        return '网段前缀必须在 0 至 $maximum 之间';
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SingleChildScrollView(
      child: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.ban) const Text('此地址在封禁期间将无法重新登录当前实例。'),
            TextFormField(
              initialValue: _address,
              autofocus: true,
              decoration: InputDecoration(
                labelText: widget.ban ? 'IP 地址' : 'IP 地址或 CIDR 网段',
              ),
              onChanged: (value) => _address = value,
              validator: _validateAddress,
            ),
            if (widget.ban)
              DropdownButtonFormField<int>(
                initialValue: _minutes,
                decoration: const InputDecoration(labelText: '有效期'),
                items: const [
                  DropdownMenuItem(value: 15, child: Text('15 分钟')),
                  DropdownMenuItem(value: 60, child: Text('1 小时')),
                  DropdownMenuItem(value: 1440, child: Text('24 小时')),
                ],
                onChanged: (value) => _minutes = value ?? 60,
              )
            else
              TextFormField(
                initialValue: _note,
                decoration: const InputDecoration(labelText: '备注（可选）'),
                onChanged: (value) => _note = value,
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
      FilledButton(onPressed: _apply, child: Text(widget.ban ? '确认封禁' : '完成')),
    ],
  );
}

class _RecoveryCommand extends StatelessWidget {
  const _RecoveryCommand({required this.label, required this.command});

  final String label;
  final String command;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, style: theme.textTheme.labelLarge),
          const SizedBox(height: 4),
          Material(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.only(left: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        command,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '复制命令：$label',
                    icon: const Icon(Icons.copy_outlined, size: 18),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: command));
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context)
                          .showSnackBar(const SnackBar(content: Text('命令已复制')));
                    },
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.only(bottom: 12),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    ),
  );
}

class _Retry extends StatelessWidget {
  const _Retry({
    required this.message,
    required this.onRetry,
    this.label = '重试',
  });

  final String message;
  final VoidCallback? onRetry;
  final String label;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Semantics(liveRegion: true, child: Text(message)),
      TextButton(onPressed: onRetry, child: Text(label)),
    ],
  );
}

_Filters _defaultFilters() {
  final today = DateUtils.dateOnly(DateTime.now());
  return (
    dates: DateTimeRange(
      start: DateTime(today.year, today.month, today.day - 6),
      end: today,
    ),
    account: '',
    ip: '',
    result: '',
    client: '',
  );
}

List<Map<String, dynamic>> _rows(Object? value) =>
    value is List ? value.whereType<Map<String, dynamic>>().toList() : [];

String _account(Map<String, dynamic> event) {
  final account = event['account']?.toString() ?? '';
  return account.isEmpty ? '未验证' : account;
}

String _result(Map<String, dynamic> event) =>
    _results[event['result']] ?? '未知结果';

bool _validAddress(String value) =>
    !value.contains('%') && InternetAddress.tryParse(value) != null;

String _formatTime(Object? value, {bool withZone = false}) {
  final date = DateTime.tryParse(value?.toString() ?? '')?.toLocal();
  if (date == null) return '—';
  String pad(int number) => number.toString().padLeft(2, '0');
  final day = '${date.year}-${pad(date.month)}-${pad(date.day)}';
  final time = '${pad(date.hour)}:${pad(date.minute)}';
  if (!withZone) return '$day $time';
  final offset = date.timeZoneOffset.inMinutes;
  final zone =
      '${offset < 0 ? '-' : '+'}${pad(offset.abs() ~/ 60)}'
      ':${pad(offset.abs() % 60)}';
  return '$day $time:${pad(date.second)} UTC$zone';
}

String _securityError(Object error, String fallback) {
  if (error is ClaraApiException) {
    if (error.data?['code'] == 'policy_conflict') {
      return '规则已由其他设备修改。请核对当前规则后重新保存。';
    }
    if (error.statusCode == 404) return '此实例版本暂不支持登录安全管理。';
    return error.message;
  }
  return fallback;
}
