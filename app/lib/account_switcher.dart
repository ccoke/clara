part of 'main.dart';

Future<void> _openAccountSwitcher(
  BuildContext context, {
  required String server,
  Map<String, dynamic>? current,
  ClaraApi? currentApi,
}) async {
  final navigator = Navigator.of(context);
  final home = await navigator.push<HomePage>(
    MaterialPageRoute(
      builder: (_) => _AccountSwitcher(
        server: server,
        current: current,
        currentApi: currentApi,
      ),
    ),
  );
  if (home != null && navigator.mounted) {
    unawaited(
      navigator.pushAndRemoveUntil<void>(
        MaterialPageRoute(builder: (_) => home),
        (_) => false,
      ),
    );
  }
}

class _AccountSwitcher extends StatefulWidget {
  const _AccountSwitcher({required this.server, this.current, this.currentApi});

  final String server;
  final Map<String, dynamic>? current;
  final ClaraApi? currentApi;

  @override
  State<_AccountSwitcher> createState() => _AccountSwitcherState();
}

class _AccountSwitcherState extends State<_AccountSwitcher> {
  late Future<Map<String, Map<String, dynamic>>> _accounts =
      OfflineStore.loadAccounts();
  bool _busy = false;
  String? _error;

  String? get _currentKey => widget.current == null
      ? null
      : OfflineStore.accountKey(widget.server, '${widget.current!['id']}');

  Future<void> _signIn({String? server, String? login}) async {
    final home = await Navigator.of(context).push<HomePage>(
      MaterialPageRoute(
        builder: (_) => LoginPage(
          addAccount: true,
          server: server ?? widget.server,
          account: login,
        ),
      ),
    );
    if (mounted && home != null) Navigator.of(context).pop(home);
  }

  Future<void> _switch(String key, Map<String, dynamic> saved) async {
    final server = saved['server'] as String;
    final user = Map<String, dynamic>.from(saved['user'] as Map);
    final token = saved['token'] as String?;
    final login = user['login']?.toString();
    if (token == null || token.isEmpty) {
      await _signIn(server: server, login: login);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    bool expired = false;
    try {
      final api = ClaraApi(baseUrl: server, token: token);
      final verifiedUser = await api.me().timeout(const Duration(seconds: 15));
      final instance = await api.instance().timeout(
        const Duration(seconds: 15),
      );
      if (verifiedUser['id'] != user['id']) {
        throw const HttpException('保存的会话与账号不匹配，请重新登录。');
      }
      final store = await OfflineStore.open(
        server: api.baseUrl,
        instanceId: '${instance['instanceId'] ?? ''}',
        userId: '${verifiedUser['id']}',
        historyGeneration:
            (instance['historyGeneration'] as num?)?.toInt() ?? 1,
        permissionRevision:
            (instance['permissionRevision'] as num?)?.toInt() ?? 1,
      );
      await OfflineStore.saveSession(
        server: api.baseUrl,
        token: token,
        user: verifiedUser,
        instance: instance,
      );
      if (mounted) {
        Navigator.of(context)
            .pop(HomePage(api: api, user: verifiedUser, offlineStore: store));
      }
    } on ClaraApiException catch (error) {
      if (error.statusCode == HttpStatus.unauthorized) {
        try {
          await OfflineStore.expireSession(key);
          expired = true;
        } catch (error) {
          if (mounted) setState(() => _error = _message(error));
        }
      } else if (mounted) {
        setState(() => _error = _message(error));
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted && expired) {
      setState(() => _accounts = OfflineStore.loadAccounts());
      await _signIn(server: server, login: login);
    }
  }

  Future<void> _forget(String key, Map<String, dynamic> saved) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (saved['token'] case final String token when token.isNotEmpty) {
        final api = ClaraApi(baseUrl: saved['server'] as String, token: token);
        try {
          await api.logout().timeout(const Duration(seconds: 15));
        } on ClaraApiException catch (error) {
          if (error.statusCode != HttpStatus.unauthorized) rethrow;
        }
      }
      await OfflineStore.forgetAccount(key);
      if (mounted) setState(() => _accounts = OfflineStore.loadAccounts());
    } catch (error) {
      if (mounted) setState(() => _error = '无法移除账号：${_message(error)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('切换账号'),
          actions: [
            IconButton(
              tooltip: '添加账号',
              onPressed: _busy ? null : () => _signIn(),
              icon: const Icon(Icons.person_add_alt_1_outlined),
            ),
          ],
        ),
        body: SafeArea(
          child: FutureBuilder(
            future: _accounts,
            builder: (context, snapshot) {
              final accounts = {
                ?_currentKey: {
                  'server': widget.server,
                  'user': widget.current,
                  'token': widget.currentApi?.token,
                },
                ...?snapshot.data,
              };
              return ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                children: [
                  if (_busy) const LinearProgressIndicator(),
                  if (_error ?? (snapshot.hasError ? '无法读取已保存的账号。' : null)
                      case final message?)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(
                        message,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                  for (final MapEntry(:key, :value) in accounts.entries)
                    _accountCard(key, value),
                  if (accounts.isEmpty &&
                      snapshot.connectionState == ConnectionState.done &&
                      !snapshot.hasError)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: OutlinedButton.icon(
                        onPressed: _busy ? null : () => _signIn(),
                        icon: const Icon(Icons.add),
                        label: const Text('添加账号'),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _accountCard(String key, Map<String, dynamic> saved) {
    final user = Map<String, dynamic>.from(saved['user'] as Map);
    final server = saved['server'] as String;
    final login = user['login']?.toString() ?? '';
    final current = key == _currentKey;
    final token = saved['token'] as String?;
    final address = Uri.tryParse(server)?.authority ?? server;
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: token == null
            ? const CircleAvatar(child: Icon(Icons.person_outline))
            : AccountAvatar(
                api: ClaraApi(baseUrl: server, token: token),
                user: user,
              ),
        title: Text(user['name']?.toString() ?? login),
        subtitle: Text(
          [
            if (login.isNotEmpty) login,
            address,
            if (token == null && !current) '需重新登录',
          ].join(' · '),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: current
            ? Chip(
                label: const Text('当前使用'),
                backgroundColor: theme.colorScheme.secondaryContainer,
                side: BorderSide.none,
              )
            : PopupMenuButton<String>(
                tooltip: '账号选项',
                enabled: !_busy,
                onSelected: (_) => _forget(key, saved),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'remove', child: Text('移出本机列表')),
                ],
              ),
        onTap: current || _busy ? null : () => _switch(key, saved),
      ),
    );
  }
}

class _AppearanceSetting extends StatelessWidget {
  const _AppearanceSetting();

  static Future<void> _writes = Future.value();

  void _select(ThemeMode mode) {
    _themeMode.value = mode;
    _writes = _writes
        .then((_) => OfflineStore.saveAppearance(mode.name))
        .catchError((Object _) {});
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ThemeMode>(
    valueListenable: _themeMode,
    builder: (context, mode, _) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          const Expanded(child: Text('外观')),
          SegmentedButton<ThemeMode>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(
                value: ThemeMode.system,
                icon: Icon(Icons.brightness_auto_outlined),
                tooltip: '跟随系统',
              ),
              ButtonSegment(
                value: ThemeMode.light,
                icon: Icon(Icons.light_mode_outlined),
                tooltip: '浅色',
              ),
              ButtonSegment(
                value: ThemeMode.dark,
                icon: Icon(Icons.dark_mode_outlined),
                tooltip: '深色',
              ),
            ],
            selected: {mode},
            onSelectionChanged: (value) => _select(value.single),
          ),
        ],
      ),
    ),
  );
}
