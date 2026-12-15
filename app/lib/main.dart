import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:forui/forui.dart';
import 'package:slider_captcha/slider_captcha.dart';
import 'package:video_player/video_player.dart';

import 'api.dart';
import 'capsule_comments.dart';
import 'capsule_conflict_merge.dart';
import 'notification_row.dart';
import 'capsule_draft_media.dart';
import 'capsule_gallery.dart';
import 'media_gallery.dart';
import 'capsule_location.dart';
import 'capsule_share_destination.dart';
import 'capsule_trash.dart';
import 'capsule_media_cache.dart';
import 'instance_settings.dart';
import 'local_gallery.dart';
import 'webdav_gallery.dart';
import 'ai_album_gallery.dart';
import 'offline_store.dart';
import 'offline_merge.dart';
import 'account_profile.dart';
import 'about_clara.dart';
import 'register_dialog.dart';
import 'share_collections.dart';
import 'share_media.dart';
import 'share_models.dart';
import 'timeline_admin.dart';
import 'timeline_milestone_card.dart';
import 'form_routes.dart';

part 'account_switcher.dart';

const _brand = Color(0xff9b432f);
const _blue = _brand;
const _page = Color(0xfffbf6ef);
final _themeMode = ValueNotifier<ThemeMode>(ThemeMode.system);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final savedMode = await OfflineStore.loadAppearance();
    _themeMode.value = ThemeMode.values.firstWhere(
      (mode) => mode.name == savedMode,
      orElse: () => ThemeMode.system,
    );
  } catch (_) {
    // Private storage may be unavailable on this platform.
  }
  runApp(const ClaraApp());
}

class ClaraApp extends StatelessWidget {
  const ClaraApp({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ThemeMode>(
    valueListenable: _themeMode,
    builder: (context, mode, _) => MaterialApp(
      title: '清来 Clara',
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: [
        ...GlobalMaterialLocalizations.delegates,
        GlobalCupertinoLocalizations.delegate,
        ...FLocalizations.localizationsDelegates,
      ],
      themeMode: mode,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: _brand),
        scaffoldBackgroundColor: _page,
        inputDecorationTheme: const InputDecorationTheme(
          filled: true,
          fillColor: Colors.white,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(14)),
            borderSide: BorderSide.none,
          ),
        ),
        cardTheme: CardThemeData(
          color: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: const BorderSide(color: Color(0xffe9edf2)),
          ),
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xfff2a48e),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xff1b1714),
        cardTheme: CardThemeData(
          color: const Color(0xff251f1b),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: const BorderSide(color: Color(0xff493a31)),
          ),
        ),
      ),
      builder: (context, child) {
        final dark =
            mode == ThemeMode.dark ||
            (mode == ThemeMode.system &&
                MediaQuery.platformBrightnessOf(context) == Brightness.dark);
        final colors = (dark ? FColors.neutralDark : FColors.neutralLight)
            .copyWith(primary: _brand, primaryForeground: Colors.white);
        return FTheme(
          data: FThemeData(touch: true, colors: colors),
          child: FSheets(child: child!),
        );
      },
      home: const LoginPage(),
    ),
  );
}

class LoginPage extends StatefulWidget {
  const LoginPage({
    super.key,
    this.addAccount = false,
    this.server,
    this.account,
  });

  final bool addAccount;
  final String? server;
  final String? account;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _account = TextEditingController();
  final _password = TextEditingController();
  final _server = TextEditingController(
    text: const String.fromEnvironment(
      'CLARA_API_BASE_URL',
      defaultValue: 'http://127.0.0.1:8080',
    ),
  );
  final _confirmPassword = TextEditingController();
  bool _loading = false;
  bool _restoring = true;
  bool _connected = false;
  bool _needsSetup = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.addAccount) {
      _restoring = false;
      if (widget.server case final server?) _server.text = server;
      if (widget.account case final account?) _account.text = account;
      if (widget.server != null) unawaited(_connect());
    } else {
      unawaited(_restoreSession());
    }
  }

  @override
  void dispose() {
    _account.dispose();
    _password.dispose();
    _server.dispose();
    _confirmPassword.dispose();
    super.dispose();
  }

  Future<void> _login() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final api = ClaraApi(baseUrl: _server.text.trim());
      final captchaToken = await _showCaptcha(api, 'login');
      if (captchaToken == null) return;
      final user = await api.login(
        _account.text.trim(),
        _password.text,
        captchaToken,
      );
      final instance = await api.instance();
      final store = await OfflineStore.open(
        server: api.baseUrl,
        instanceId: '${instance['instanceId'] ?? ''}',
        userId: '${user['id']}',
        historyGeneration:
            (instance['historyGeneration'] as num?)?.toInt() ?? 1,
        permissionRevision:
            (instance['permissionRevision'] as num?)?.toInt() ?? 1,
      );
      await OfflineStore.saveSession(
        server: api.baseUrl,
        token: api.token!,
        user: user,
        instance: instance,
      );
      if (!mounted) return;
      final home = HomePage(api: api, user: user, offlineStore: store);
      if (widget.addAccount) {
        Navigator.of(context).pop(home);
      } else {
        await Navigator.of(context)
            .pushReplacement(MaterialPageRoute(builder: (_) => home));
      }
    } catch (error) {
      if (mounted) setState(() => _error = _loginMessage(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _restoreSession() async {
    try {
      final saved = await OfflineStore.loadSession();
      final configuredServer = await OfflineStore.loadConnectedServer();
      if (!mounted) return;
      if (configuredServer != null) _server.text = configuredServer;
      if (saved == null) {
        if (configuredServer != null) await _connect();
        return;
      }
      final server = saved['server']?.toString() ?? '';
      final token = saved['token']?.toString() ?? '';
      final savedUser = saved['user'];
      if (server.isEmpty || token.isEmpty || savedUser is! Map) return;
      _server.text = server;
      if (configuredServer != server) {
        await OfflineStore.saveConnectedServer(server);
      }
      if (!mounted) return;
      final api = ClaraApi(baseUrl: server, token: token);
      Map<String, dynamic> user = Map<String, dynamic>.from(savedUser);
      Map<String, dynamic> instance = saved['instance'] is Map
          ? Map<String, dynamic>.from(saved['instance'] as Map)
          : <String, dynamic>{
              'instanceId': '',
              'historyGeneration': 1,
              'permissionRevision': 1,
            };
      try {
        user = await api.me();
        instance = await api.instance();
        await OfflineStore.saveSession(
          server: server,
          token: token,
          user: user,
          instance: instance,
        );
      } on ClaraApiException catch (error) {
        if (error.statusCode != HttpStatus.unauthorized) rethrow;
        await OfflineStore.expireSession(
          OfflineStore.accountKey(server, '${user['id']}'),
        );
        if (mounted) {
          _account.text = user['login']?.toString() ?? '';
          await _connect();
          if (mounted && _connected) {
            setState(() => _error = '登录已过期，请重新登录。');
          }
        }
        return;
      } on SocketException {
        // The stored session still opens cached data when the instance is offline.
      } on HttpException {
        // Android's HTTP client can report a refused or interrupted connection
        // as HttpException instead of SocketException on a cold offline start.
      } on TimeoutException {
        // Keep the saved session and open its local data while offline.
      }
      final store = await OfflineStore.open(
        server: server,
        instanceId: '${instance['instanceId'] ?? ''}',
        userId: '${user['id']}',
        historyGeneration:
            (instance['historyGeneration'] as num?)?.toInt() ?? 1,
        permissionRevision:
            (instance['permissionRevision'] as num?)?.toInt() ?? 1,
      );
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => HomePage(api: api, user: user, offlineStore: store),
        ),
      );
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() => _error = '无法恢复本机离线会话：${error.message ?? error.code}');
      }
    } catch (_) {
      // Keep the address form available if local restore fails.
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  Future<void> _connect() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final api = ClaraApi(baseUrl: _server.text.trim());
      final instance = await api.instance().timeout(
        const Duration(seconds: 15),
      );
      final initialized = instance['initialized'];
      if (initialized is! bool) {
        throw const HttpException('无法识别 Clara 实例状态');
      }
      if (!widget.addAccount) {
        await OfflineStore.saveConnectedServer(api.baseUrl);
      }
      if (!mounted) return;
      setState(() {
        _server.text = api.baseUrl;
        _connected = true;
        _needsSetup = !initialized;
      });
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _initialize() async {
    final account = _account.text.trim();
    final password = _password.text;
    String? validationError;
    if (!RegExp(r'^[A-Za-z0-9_.-]{3,64}$').hasMatch(account)) {
      validationError = '用户名需为 3–64 位字母、数字、点、下划线或短横线';
    } else if (password.length < 8) {
      validationError = '密码至少需要 8 位';
    } else if (password != _confirmPassword.text) {
      validationError = '两次输入的密码不一致';
    }
    if (validationError != null) {
      setState(() => _error = validationError);
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final api = ClaraApi(baseUrl: _server.text);
      await api.setup(account, password, account);
      if (!mounted) return;
      setState(() {
        _needsSetup = false;
        _password.clear();
        _confirmPassword.clear();
      });
    } on ClaraApiException catch (error) {
      if (!mounted) return;
      if (error.statusCode == HttpStatus.conflict &&
          (await ClaraApi(baseUrl: _server.text)
                  .instance()
                  .timeout(const Duration(seconds: 15))
                  .catchError(
                    (Object _) => <String, dynamic>{},
                  ))['initialized'] ==
              true) {
        if (!mounted) return;
        setState(() {
          _needsSetup = false;
          _password.clear();
          _confirmPassword.clear();
          _error = '实例已初始化，请登录';
        });
      } else if (mounted) {
        setState(() => _error = _message(error));
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<String?> _showCaptcha(ClaraApi api, String purpose) =>
      showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _ClaraCaptchaDialog(api: api, purpose: purpose),
      );

  Future<void> _register() async {
    final result = await Navigator.of(context)
        .push<({String account, String password})>(
          MaterialPageRoute(
            builder: (_) =>
                RegisterPage(api: ClaraApi(baseUrl: _server.text.trim())),
          ),
        );
    if (!mounted || result == null) return;
    _account.text = result.account;
    _password.text = result.password;
    await _login();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !widget.addAccount || !_loading,
    child: Scaffold(
      appBar: widget.addAccount ? AppBar(title: const Text('登录账号')) : null,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Image.asset(
                      'assets/clara-mark.png',
                      width: 76,
                      height: 76,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '清来 Clara',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.headlineMedium,
                  ),
                  const SizedBox(height: 8),
                  const Text('记录家庭时间线，和重要的人一起回看', textAlign: TextAlign.center),
                  const SizedBox(height: 30),
                  if (_restoring)
                    const Center(child: CircularProgressIndicator())
                  else ...[
                    if (!_connected)
                      TextField(
                        controller: _server,
                        enabled: !_loading,
                        autocorrect: false,
                        keyboardType: TextInputType.url,
                        decoration: const InputDecoration(
                          labelText: 'Clara 实例地址',
                          prefixIcon: Icon(Icons.dns_outlined),
                        ),
                        onSubmitted: (_) => _connect(),
                      )
                    else ...[
                      if (widget.addAccount) ...[
                        Text(
                          Uri.tryParse(_server.text)?.authority ?? _server.text,
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (_needsSetup) ...[
                        Text(
                          '初始化 Clara 实例',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        const SizedBox(height: 12),
                      ],
                      TextField(
                        controller: _account,
                        enabled: !_loading,
                        autocorrect: false,
                        decoration: InputDecoration(
                          labelText: _needsSetup ? '管理员账号' : '账号',
                          prefixIcon: const Icon(Icons.person_outline),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _password,
                        enabled: !_loading,
                        obscureText: true,
                        decoration: InputDecoration(
                          labelText: _needsSetup ? '密码（至少 8 位）' : '密码',
                          prefixIcon: const Icon(Icons.lock_outline),
                        ),
                        onSubmitted: _needsSetup ? null : (_) => _login(),
                      ),
                      if (_needsSetup) ...[
                        const SizedBox(height: 12),
                        TextField(
                          controller: _confirmPassword,
                          enabled: !_loading,
                          obscureText: true,
                          decoration: const InputDecoration(
                            labelText: '确认密码',
                            prefixIcon: Icon(Icons.lock_outline),
                          ),
                          onSubmitted: (_) => _initialize(),
                        ),
                      ],
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 52),
                      ),
                      onPressed: _loading
                          ? null
                          : !_connected
                          ? _connect
                          : _needsSetup
                          ? _initialize
                          : _login,
                      child: _loading
                          ? const SizedBox.square(
                              dimension: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(
                              !_connected
                                  ? '下一步'
                                  : _needsSetup
                                  ? '创建管理员'
                                  : '登录',
                            ),
                    ),
                    if (_connected && !_needsSetup) ...[
                      const SizedBox(height: 8),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 48),
                        ),
                        onPressed: _loading ? null : _register,
                        child: const Text('创建账号 / 使用邀请'),
                      ),
                    ],
                    if (_connected || !widget.addAccount)
                      FutureBuilder(
                        future: widget.addAccount
                            ? null
                            : OfflineStore.loadAccounts(),
                        builder: (context, snapshot) {
                          final hasAccounts = snapshot.data?.isNotEmpty == true;
                          if (!_connected && !hasAccounts) {
                            return const SizedBox.shrink();
                          }
                          final colors = Theme.of(context).colorScheme;
                          final style = TextButton.styleFrom(
                            foregroundColor: colors.onSurfaceVariant,
                            minimumSize: const Size(0, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            iconSize: 18,
                          );
                          return Column(
                            children: [
                              const SizedBox(height: 16),
                              Divider(height: 1, color: colors.outlineVariant),
                              const SizedBox(height: 4),
                              Wrap(
                                alignment: WrapAlignment.center,
                                spacing: 8,
                                children: [
                                  if (_connected)
                                    TextButton.icon(
                                      style: style,
                                      onPressed: _loading
                                          ? null
                                          : () => setState(() {
                                              _connected = false;
                                              _account.clear();
                                              _password.clear();
                                              _confirmPassword.clear();
                                              _error = null;
                                            }),
                                      icon: const Icon(Icons.dns_outlined),
                                      label: const Text('更换实例地址'),
                                    ),
                                  if (hasAccounts)
                                    TextButton.icon(
                                      style: style,
                                      onPressed: _loading
                                          ? null
                                          : () => _openAccountSwitcher(
                                              context,
                                              server: _server.text,
                                            ),
                                      icon: const Icon(
                                        Icons.switch_account_outlined,
                                      ),
                                      label: const Text('切换账号'),
                                    ),
                                ],
                              ),
                            ],
                          );
                        },
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _CapsuleDraftSheet extends StatefulWidget {
  const _CapsuleDraftSheet({
    required this.initialTitle,
    required this.initialBody,
    required this.builder,
  });

  final String initialTitle;
  final String initialBody;
  final Widget Function(
    BuildContext context,
    TextEditingController title,
    TextEditingController body,
    FocusNode titleFocus,
    FocusNode bodyFocus,
  )
  builder;

  @override
  State<_CapsuleDraftSheet> createState() => _CapsuleDraftSheetState();
}

class _CapsuleDraftSheetState extends State<_CapsuleDraftSheet> {
  late final TextEditingController _title = TextEditingController(
    text: widget.initialTitle,
  );
  late final TextEditingController _body = TextEditingController(
    text: widget.initialBody,
  );
  final FocusNode _titleFocus = FocusNode();
  final FocusNode _bodyFocus = FocusNode();

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _title, _body, _titleFocus, _bodyFocus);

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    _titleFocus.dispose();
    _bodyFocus.dispose();
    super.dispose();
  }
}

class _ClaraCaptchaDialog extends StatefulWidget {
  const _ClaraCaptchaDialog({required this.api, required this.purpose});

  final ClaraApi api;
  final String purpose;

  @override
  State<_ClaraCaptchaDialog> createState() => _ClaraCaptchaDialogState();
}

class _ClaraCaptchaDialogState extends State<_ClaraCaptchaDialog> {
  Map<String, dynamic>? _challenge;
  String? _error;
  bool _loading = true;
  bool _verifying = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _loadChallenge();
  }

  Future<void> _loadChallenge({String? error}) async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _verifying = false;
      _error = error;
      _challenge = null;
    });
    try {
      final result = await widget.api.authCaptcha(widget.purpose);
      final data = result['data'] is Map
          ? Map<String, dynamic>.from(result['data'] as Map)
          : result;
      if (!mounted || generation != _generation) return;
      setState(() {
        _challenge = data;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _error = _message(error);
        _loading = false;
      });
    }
  }

  String _imageBase64(dynamic value) {
    final source = value?.toString() ?? '';
    final comma = source.indexOf(',');
    return source.startsWith('data:') && comma >= 0
        ? source.substring(comma + 1)
        : source;
  }

  Future<void> _verify(double fraction) async {
    final challenge = _challenge;
    if (challenge == null || _verifying) return;
    setState(() {
      _verifying = true;
      _error = null;
    });
    try {
      final width = (challenge['width'] as num?)?.toDouble() ?? 280;
      final token = await widget.api.verifyAuthCaptcha(
        captchaId: '${challenge['captchaId'] ?? ''}',
        target: fraction.clamp(0, 1) * width,
        purpose: widget.purpose,
      );
      if (mounted) Navigator.of(context).pop(token);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = _message(error);
        _verifying = false;
      });
      await _loadChallenge(error: _message(error));
    }
  }

  @override
  Widget build(BuildContext context) {
    final challenge = _challenge;
    final background = _imageBase64(challenge?['bgImage']);
    final piece = _imageBase64(challenge?['sliderImage']);
    final y = (challenge?['sliderY'] as num?)?.toDouble() ?? 0;
    final height = (challenge?['height'] as num?)?.toDouble() ?? 155;

    final captchaMedia = MediaQuery.of(context);
    final imageWidth = (challenge?['width'] as num?)?.toDouble() ?? 280;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      contentPadding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      scrollable: true,
      title: const Text('安全验证'),
      content: SizedBox(
        width: imageWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(24),
                child: CircularProgressIndicator(),
              )
            else if (challenge == null)
              const Text('验证码加载失败，请刷新重试。')
            else
              FittedBox(
                fit: BoxFit.scaleDown,
                child: SizedBox(
                  width: imageWidth,
                  child: MediaQuery(
                    // The package measures the drag in image pixels. Scale
                    // the picture and track together if the dialog is narrow.
                    data: captchaMedia.copyWith(
                      size: Size(imageWidth, captchaMedia.size.height),
                    ),
                    child: IconTheme(
                      data: IconThemeData(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: SliderCaptchaClient(
                          key: ValueKey(_generation),
                          provider: SliderCaptchaClientProvider(
                            puzzleBase64: background,
                            pieceBase64: piece,
                            coordinatesY: y / height,
                          ),
                          titleSlider: '向右滑动完成拼图',
                          titleStyle: const TextStyle(
                            fontSize: 12,
                            color: Colors.black87,
                          ),
                          onConfirm: _verify,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            if (_verifying) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(),
            ],
            if (_error != null) ...[
              const SizedBox(height: 10),
              Semantics(
                liveRegion: true,
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _loading || _verifying ? null : _loadChallenge,
                icon: const Icon(Icons.refresh),
                label: const Text('刷新验证码'),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _verifying ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

class ClaraAccessibleTextField extends StatelessWidget {
  const ClaraAccessibleTextField({
    required this.label,
    required this.controller,
    required this.focusNode,
    required this.maxLength,
    this.maxLines = 1,
    this.autofocus = false,
    super.key,
  });

  final String label;
  final TextEditingController controller;
  final FocusNode focusNode;
  final int maxLength;
  final int maxLines;
  final bool autofocus;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    focusNode: focusNode,
    autofocus: autofocus,
    maxLength: maxLength,
    maxLines: maxLines,
    decoration: InputDecoration(labelText: label),
  );
}

class HomePage extends StatefulWidget {
  const HomePage({
    required this.api,
    required this.user,
    required this.offlineStore,
    super.key,
  });

  final ClaraApi api;
  final Map<String, dynamic> user;
  final OfflineStore offlineStore;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  late Map<String, dynamic> _user;
  bool _loggingOut = false;
  Timer? _notificationTimer;
  int _notificationRequest = 0;
  bool _updatingRead = false;
  bool _openingNotification = false;
  final Set<String> _updatingCommentLikes = {};
  int _tab = 0;
  final _searchController = TextEditingController();
  String _searchQuery = '';
  Timer? _searchDebounce;
  int _searchGeneration = 0;
  List<CapsuleItem> _searchResults = [];
  int _searchTotal = 0;
  int? _searchNextOffset;
  bool _searchLoading = false;
  String? _searchError;
  bool _loading = true;
  String? _error;
  List<Timeline> _timelines = [];
  List<CapsuleItem> _capsules = [];
  final _timelineScroll = ScrollController();
  final _milestoneScroll = ScrollController();
  Future<void> _capsuleCacheWrite = Future.value();
  bool _milestonesOnly = false;
  List<CapsuleItem> _milestones = [];
  int? _milestoneNextOffset = 0;
  bool _loadingMilestones = false;
  bool _milestonesOffline = false;
  bool _milestonePageFailed = false;
  int _timelineLoadGeneration = 0;
  int? _capsuleNextOffset;
  int? _capsuleTotal;
  int? _milestoneTotal;
  bool _loadingMoreCapsules = false;
  String? _capsulePageError;
  List<Map<String, dynamic>> _notifications = [];
  String? _selectedTimelineId;
  int _syncConflictCount = 0;
  final Set<String> _likingCapsules = {};
  final Map<String, Object> _engagementRefreshes = {};
  late final _newCapsuleMedia = CapsuleDraftMedia(
    widget.api,
    widget.offlineStore,
  );
  final _editCapsuleMedia = <String, CapsuleDraftMedia>{};
  final _openCapsuleEditors = <String>{};
  final Map<String, Map<String, dynamic>> _editCapsuleDrafts = {};
  String _capsuleDraftTitle = '';
  String _capsuleDraftBody = '';
  DateTime? _capsuleDraftDate;
  CapsuleLocation? _capsuleDraftLocation;
  bool _capsuleDraftMilestone = false;
  ({String timelineId, ShareCollection collection})? _capsuleDraftShare;
  final _sharingCapsuleOperations = <String>{};

  Timeline? get _currentTimeline {
    for (final timeline in _timelines) {
      if (timeline.id == _selectedTimelineId && !timeline.archived) {
        return timeline;
      }
    }
    return _timelines.where((timeline) => !timeline.archived).firstOrNull;
  }

  @override
  void initState() {
    super.initState();
    _user = widget.user;
    WidgetsBinding.instance.addObserver(this);
    _timelineScroll.addListener(_onTimelineScroll);
    _milestoneScroll.addListener(_onMilestoneScroll);
    _startNotificationRefresh();
    _reload();
  }

  void _startNotificationRefresh() {
    _notificationTimer?.cancel();
    unawaited(_refreshNotifications());
    _notificationTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _refreshNotifications(),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startNotificationRefresh();
    } else {
      _notificationTimer?.cancel();
    }
  }

  Future<void> _refreshNotifications() async {
    if (_updatingRead) return;
    final request = ++_notificationRequest;
    try {
      final notifications = await widget.api.notifications();
      if (!mounted || request != _notificationRequest) return;
      setState(() => _notifications = notifications);
    } catch (_) {
      // Keep the last unread badge when the instance is temporarily unavailable.
    }
  }

  Future<bool> _markNotificationsRead([String? id]) async {
    if (_updatingRead) return false;
    _updatingRead = true;
    _notificationRequest++;
    try {
      if (id == null) {
        await widget.api.markNotificationsRead();
      } else {
        await widget.api.markNotificationRead(id);
      }
      if (mounted) {
        setState(
          () => _notifications = [
            for (final item in _notifications)
              if (id == null || '${item['id']}' == id)
                {...item, 'read': true}
              else
                item,
          ],
        );
      }
      return true;
    } catch (error) {
      _showError(error);
      return false;
    } finally {
      _updatingRead = false;
      if (mounted) unawaited(_refreshNotifications());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _notificationTimer?.cancel();
    _timelineLoadGeneration++;
    _timelineScroll.dispose();
    _milestoneScroll.dispose();
    _searchDebounce?.cancel();
    _searchGeneration++;
    _searchController.dispose();
    _newCapsuleMedia.dispose();
    for (final draft in _editCapsuleMedia.values) {
      draft.dispose();
    }
    super.dispose();
  }

  int _startTimelineLoad({bool switchTimeline = false}) {
    final generation = ++_timelineLoadGeneration;
    setState(() {
      _loading = true;
      _loadingMoreCapsules = false;
      _capsuleNextOffset = null;
      _capsulePageError = null;
      _milestones = [];
      _milestoneNextOffset = 0;
      _loadingMilestones = false;
      _milestonesOffline = false;
      _milestonePageFailed = false;
      if (switchTimeline) {
        _milestonesOnly = false;
        _capsules = [];
        _capsuleTotal = null;
        _milestoneTotal = null;
      }
    });
    if (switchTimeline && _timelineScroll.hasClients) {
      _timelineScroll.jumpTo(0);
    }
    return generation;
  }

  bool _isCurrentTimelineLoad(int generation) =>
      mounted && generation == _timelineLoadGeneration;

  String? _timelineToDisplay(List<Timeline> timelines) {
    if (timelines.any(
      (item) => item.id == _selectedTimelineId && !item.archived,
    )) {
      return _selectedTimelineId;
    }
    return timelines.where((item) => !item.archived).firstOrNull?.id;
  }

  List<CapsuleItem> _visibleCapsules(
    String timelineId,
    List<CapsuleItem> items,
  ) => _mergePending(timelineId, items).where((item) => !item.deleted).toList();

  void _applyCapsulePage(String timelineId, CapsulePage page) {
    _capsules = _visibleCapsules(timelineId, page.items);
    _capsuleNextOffset = page.nextOffset;
    _capsuleTotal = page.total;
    _milestoneTotal = page.milestoneTotal;
  }

  bool _canShowOfflineCapsules(Object error) =>
      error is! ClaraApiException ||
      (error.statusCode != HttpStatus.unauthorized &&
          error.statusCode != HttpStatus.forbidden &&
          error.statusCode != HttpStatus.notFound);

  Future<void> _reload() async {
    if (!mounted) return;
    final generation = _startTimelineLoad();
    try {
      await _syncPendingOperations();
      if (!_isCurrentTimelineLoad(generation)) return;
      final timelines = await widget.api.timelines();
      if (!_isCurrentTimelineLoad(generation)) return;
      await widget.offlineStore.saveTimelines(
        timelines.map((item) => item.toJson()).toList(),
      );
      if (!_isCurrentTimelineLoad(generation)) return;
      final selected = _timelineToDisplay(timelines);
      final page = selected == null
          ? null
          : await _loadTimelineCapsules(selected, generation);
      if (!_isCurrentTimelineLoad(generation)) return;
      setState(() {
        _timelines = timelines;
        if (_selectedTimelineId != selected) _milestonesOnly = false;
        _selectedTimelineId = selected;
        if (selected != null && page != null) {
          _applyCapsulePage(selected, page);
        } else {
          _capsules = [];
          _capsuleTotal = null;
          _milestoneTotal = null;
        }
        _error = _syncConflictCount > 0
            ? '在线 · $_syncConflictCount 项需要处理版本冲突'
            : null;
      });
    } catch (error) {
      if (!_isCurrentTimelineLoad(generation)) return;
      if (!_canShowOfflineCapsules(error)) {
        setState(() {
          _capsules = [];
          _capsuleTotal = null;
          _milestoneTotal = null;
          _error = _message(error);
        });
        return;
      }
      final timelines = (await widget.offlineStore.timelines())
          .map(Timeline.fromJson)
          .toList();
      if (!_isCurrentTimelineLoad(generation)) return;
      final selected = _timelineToDisplay(timelines);
      final cached = selected == null
          ? <CapsuleItem>[]
          : await _cachedTimelineCapsules(selected);
      if (!_isCurrentTimelineLoad(generation)) return;
      setState(() {
        _timelines = timelines;
        if (_selectedTimelineId != selected) _milestonesOnly = false;
        _selectedTimelineId = selected;
        _capsules = selected == null ? [] : _visibleCapsules(selected, cached);
        _capsuleTotal = null;
        _milestoneTotal = null;
        _error = '${timelines.isEmpty ? '' : '离线模式 · '}${_message(error)}';
      });
    } finally {
      if (_isCurrentTimelineLoad(generation)) {
        setState(() => _loading = false);
        _checkTimelineAfterLayout();
      }
    }
  }

  Future<List<CapsuleItem>> _cachedTimelineCapsules(String timelineId) async =>
      (await widget.offlineStore.capsules(timelineId))
          .map(CapsuleItem.fromJson)
          .toList();

  List<CapsuleItem> _mergePending(String timelineId, List<CapsuleItem> remote) {
    final merged = {for (final capsule in remote) capsule.id: capsule};
    for (final operation in widget.offlineStore.pendingOperations) {
      if (operation['timelineId'] != timelineId) {
        continue;
      }
      final kind = operation['kind'];
      if (kind == 'delete_capsule' || kind == 'restore_capsule') {
        final key = '${operation['capsuleId']}';
        final existing = merged[key];
        if (existing != null) {
          merged[key] = CapsuleItem.fromJson({
            ...existing.toJson(),
            'deleted': kind == 'delete_capsule',
            'pendingSync': true,
            'syncConflict': operation['conflict'] is Map,
          });
        }
        continue;
      }
      if (kind != 'save_capsule' && kind != 'edit_deleted_capsule') continue;
      final payload = operation['capsule'];
      if (payload is! Map) continue;
      final id = '${operation['capsuleId']}';
      final existing = merged[id];
      if (kind == 'edit_deleted_capsule' && existing == null) continue;
      merged[id] = CapsuleItem.fromJson({
        ...Map<String, dynamic>.from(payload),
        if (existing != null) 'likes': existing.likes,
        if (existing != null) 'likedByMe': existing.likedByMe,
        if (existing != null) 'authorId': existing.authorId,
        if (existing != null) 'createdAt': existing.createdAt,
        if (existing != null) 'comments': existing.comments,
        if (existing != null && !payload.containsKey('location'))
          'location': existing.location?.toJson(),
        'deleted': kind == 'edit_deleted_capsule',
        'version': operation['baseVersion'] ?? 0,
        'pendingSync': true,
        'syncConflict': operation['conflict'] is Map,
      });
    }
    return merged.values.toList()..sort((a, b) {
      final byDate = (b.eventDate ?? DateTime(1970)).compareTo(
        a.eventDate ?? DateTime(1970),
      );
      if (byDate != 0) return byDate;
      final byCreated = (b.createdAt ?? 0).compareTo(a.createdAt ?? 0);
      return byCreated == 0 ? b.id.compareTo(a.id) : byCreated;
    });
  }

  Future<CapsulePage?> _loadTimelineCapsules(
    String timelineId,
    int generation,
  ) async {
    final store = widget.offlineStore;
    await _capsuleCacheWrite;
    if (!_isCurrentTimelineLoad(generation)) return null;
    final snapshots = {
      for (final item in await _cachedTimelineCapsules(timelineId))
        item.id: item,
    };
    var cursor = store.syncCursor(timelineId);
    var changes = await widget.api.cachedCapsuleChanges(
      timelineId,
      cursor,
      metadataOnly: snapshots.isEmpty,
    );
    if (!_isCurrentTimelineLoad(generation)) return null;
    final historyGeneration =
        (changes['historyGeneration'] as num?)?.toInt() ?? 1;
    final permissionRevision =
        (changes['permissionRevision'] as num?)?.toInt() ?? 1;
    final identityChanged =
        historyGeneration != store.historyGeneration ||
        permissionRevision != store.permissionRevision;
    final reset = changes['resetRequired'] == true || identityChanged;
    if (reset) {
      snapshots.clear();
      // A changed instance or permission revision invalidates saved snapshots
      // for the account, including timelines that are not currently visible.
      await store.invalidateSnapshots();
      if (!_isCurrentTimelineLoad(generation)) return null;
    }

    if (reset || snapshots.isEmpty) {
      cursor =
          (changes['latestCursor'] as num?)?.toInt() ??
          (changes['cursor'] as num?)?.toInt() ??
          0;
    } else {
      // The sync feed only updates downloaded records. Earlier pages remain
      // server-paged, and engagement for displayed cards comes from that page.
      while (true) {
        _updateCachedCapsules(snapshots, changes);
        final next = (changes['cursor'] as num?)?.toInt() ?? cursor;
        final latest = (changes['latestCursor'] as num?)?.toInt() ?? next;
        final caughtUp = next <= cursor || next >= latest;
        cursor = next;
        if (caughtUp) break;
        changes = await widget.api.cachedCapsuleChanges(
          timelineId,
          cursor,
          metadataOnly: false,
        );
        if (!_isCurrentTimelineLoad(generation)) return null;
        if (changes['resetRequired'] == true ||
            changes['historyGeneration'] != historyGeneration ||
            changes['permissionRevision'] != permissionRevision) {
          await store.invalidateSnapshots();
          if (!_isCurrentTimelineLoad(generation)) return null;
          return _loadTimelineCapsules(timelineId, generation);
        }
      }
    }

    final page = await widget.api.capsulePage(timelineId);
    if (!_isCurrentTimelineLoad(generation)) return null;
    for (final item in page.items) {
      snapshots[item.id] = item;
    }
    await store.saveCapsules(
      timelineId,
      snapshots.values.map((item) => item.toJson()).toList(),
    );
    if (!_isCurrentTimelineLoad(generation)) return null;
    await store.saveSyncState(
      timelineId,
      cursor: cursor,
      historyGeneration: historyGeneration,
      permissionRevision: permissionRevision,
    );
    return page;
  }

  void _updateCachedCapsules(
    Map<String, CapsuleItem> snapshots,
    Map<String, dynamic> changes,
  ) {
    for (final value in changes['items'] as List? ?? const <dynamic>[]) {
      if (value is! Map) continue;
      final id = value['capsuleId'];
      final previous = snapshots[id];
      if (previous == null) continue;
      final payload = value['payload'];
      if (payload is Map && payload['purged'] == true) {
        snapshots.remove(id);
        continue;
      }
      final deletedChange = value['kind'] == 'deleted';
      final tombstone =
          deletedChange && (payload is! Map || !payload.containsKey('title'));
      final deleted =
          deletedChange || (payload is Map && payload['deleted'] == true);
      if (!tombstone && payload is! Map) continue;
      snapshots[previous.id] = CapsuleItem.fromJson({
        ...previous.toJson(),
        if (!tombstone && payload is Map) ...Map<String, dynamic>.from(payload),
        'likes': previous.likes,
        'likedByMe': previous.likedByMe,
        'comments': previous.comments,
        'version': value['version'] ?? previous.version,
        'pendingSync': false,
        'syncConflict': false,
        'deleted': deleted,
      });
    }
  }

  Future<void> _cacheCapsules(
    String timelineId,
    Iterable<CapsuleItem> capsules, {
    int? generation,
  }) {
    final write = _capsuleCacheWrite.then((_) async {
      final cached = await _cachedTimelineCapsules(timelineId);
      if (generation != null && !_isCurrentTimelineLoad(generation)) return;
      final snapshots = {
        for (final item in cached) item.id: item,
        for (final item in capsules) item.id: item,
      };
      await widget.offlineStore.saveCapsules(
        timelineId,
        snapshots.values.map((item) => item.toJson()).toList(),
      );
    });
    _capsuleCacheWrite = write.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return write;
  }

  void _onTimelineScroll() {
    if (_milestonesOnly ||
        !_timelineScroll.hasClients ||
        !_timelineScroll.position.hasContentDimensions ||
        _timelineScroll.position.extentAfter > 700 ||
        _capsulePageError != null) {
      return;
    }
    unawaited(_loadMoreCapsules());
  }

  void _checkTimelineAfterLayout() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_milestonesOnly) {
        _onMilestoneScroll();
      } else {
        _onTimelineScroll();
      }
    });
  }

  void _setMilestoneFilter(bool selected) {
    if (_milestonesOnly == selected || _currentTimeline == null) return;
    setState(() => _milestonesOnly = selected);
    if (selected && _milestoneNextOffset == 0 && !_milestonePageFailed) {
      unawaited(_loadMoreMilestones());
    }
    _checkTimelineAfterLayout();
  }

  void _onMilestoneScroll() {
    if (!_milestonesOnly || _milestonePageFailed) return;
    if (_milestoneNextOffset != 0 &&
        (!_milestoneScroll.hasClients ||
            !_milestoneScroll.position.hasContentDimensions ||
            _milestoneScroll.position.extentAfter > 400)) {
      return;
    }
    unawaited(_loadMoreMilestones());
  }

  Future<void> _loadMoreMilestones() async {
    final timelineId = _selectedTimelineId;
    final offset = _milestoneNextOffset;
    if (_tab != 0 ||
        !_milestonesOnly ||
        _loading ||
        _loadingMilestones ||
        timelineId == null ||
        offset == null) {
      return;
    }
    final generation = _timelineLoadGeneration;
    setState(() {
      _loadingMilestones = true;
      _milestonePageFailed = false;
    });
    try {
      final page = await widget.api.capsulePage(
        timelineId,
        offset: offset,
        milestones: true,
      );
      if (!_isCurrentTimelineLoad(generation)) return;
      await _cacheCapsules(timelineId, page.items, generation: generation);
      if (!_isCurrentTimelineLoad(generation)) return;
      setState(() {
        _milestones = [if (offset != 0) ..._milestones, ...page.items];
        _milestoneNextOffset = page.nextOffset;
        _milestoneTotal = page.milestoneTotal ?? page.total;
        _milestonesOffline = false;
      });
    } catch (error) {
      if (!_isCurrentTimelineLoad(generation)) return;
      final offline = _canShowOfflineCapsules(error);
      final cached = offline && offset == 0
          ? await _cachedTimelineCapsules(timelineId)
          : null;
      if (!_isCurrentTimelineLoad(generation)) return;
      setState(() {
        if (!offline) _milestones = [];
        if (cached != null) _milestones = cached;
        _milestonesOffline = offline;
        _milestonePageFailed = true;
      });
    } finally {
      if (_isCurrentTimelineLoad(generation)) {
        setState(() => _loadingMilestones = false);
        _checkTimelineAfterLayout();
      }
    }
  }

  Future<void> _loadMoreCapsules() async {
    final timelineId = _selectedTimelineId;
    final offset = _capsuleNextOffset;
    if (_tab != 0 ||
        _loading ||
        _loadingMoreCapsules ||
        timelineId == null ||
        offset == null) {
      return;
    }
    final generation = _timelineLoadGeneration;
    setState(() {
      _loadingMoreCapsules = true;
      _capsulePageError = null;
    });
    try {
      final page = await widget.api.capsulePage(timelineId, offset: offset);
      if (!_isCurrentTimelineLoad(generation)) return;
      await _cacheCapsules(timelineId, page.items, generation: generation);
      if (!_isCurrentTimelineLoad(generation)) return;
      setState(() {
        _applyCapsulePage(
          timelineId,
          CapsulePage(
            items: [..._capsules, ...page.items],
            total: page.total,
            milestoneTotal: page.milestoneTotal,
            nextOffset: page.nextOffset,
          ),
        );
      });
    } catch (error) {
      if (_isCurrentTimelineLoad(generation)) {
        setState(() => _capsulePageError = _message(error));
      }
    } finally {
      if (_isCurrentTimelineLoad(generation)) {
        setState(() => _loadingMoreCapsules = false);
        _checkTimelineAfterLayout();
      }
    }
  }

  Future<void> _syncPendingOperations() async {
    var conflicts = 0;
    for (final operation in widget.offlineStore.pendingOperations) {
      if (operation['conflict'] is Map) {
        conflicts++;
        continue;
      }
      try {
        final prepared = await _prepareLocalMedia(operation);
        await widget.api.applySyncOperation(prepared);
        await _shareSavedCapsule(prepared);
        await widget.offlineStore.complete('${operation['operationId']}');
      } on ClaraApiException catch (error) {
        if (error.statusCode == HttpStatus.conflict) {
          conflicts++;
          await widget.offlineStore.markConflict(
            '${operation['operationId']}',
            error.data,
          );
          continue;
        }
        rethrow;
      }
    }
    _syncConflictCount = conflicts;
  }

  Future<Map<String, dynamic>> _prepareLocalMedia(
    Map<String, dynamic> operation,
  ) async {
    final mediaIds = (operation['localMediaIds'] as List? ?? const [])
        .map((value) => value.toString())
        .toList();
    if (mediaIds.isEmpty) return operation;
    final prepared = Map<String, dynamic>.from(operation);
    final capsule = Map<String, dynamic>.from(operation['capsule'] as Map);
    final capsuleMedia = (capsule['mediaIds'] as List? ?? const [])
        .map((value) => value.toString())
        .toList();
    final remaining = List<String>.from(mediaIds);
    for (final localId in mediaIds) {
      final path = await widget.offlineStore.localMediaPath(localId);
      if (path == null) {
        throw HttpException('离线素材已丢失，请从本地重新选择后同步');
      }
      final remoteId = await widget.api.uploadFile(path, uploadId: localId);
      await widget.offlineStore.aliasLocalMedia(localId, remoteId);
      final index = capsuleMedia.indexOf(localId);
      if (index >= 0) capsuleMedia[index] = remoteId;
      remaining.remove(localId);
      prepared['capsule'] = {...capsule, 'mediaIds': capsuleMedia};
      prepared['localMediaIds'] = remaining;
      await widget.offlineStore.replacePending(prepared);
    }
    return prepared;
  }

  Future<void> _selectTimeline(String id) async {
    final generation = _startTimelineLoad(
      switchTimeline: _selectedTimelineId != id,
    );
    setState(() => _selectedTimelineId = id);
    try {
      final page = await _loadTimelineCapsules(id, generation);
      if (!_isCurrentTimelineLoad(generation) || page == null) return;
      setState(() {
        _applyCapsulePage(id, page);
        _error = null;
      });
    } catch (error) {
      if (!_isCurrentTimelineLoad(generation)) return;
      final offline = _canShowOfflineCapsules(error);
      final cached = offline
          ? await _cachedTimelineCapsules(id)
          : <CapsuleItem>[];
      if (!_isCurrentTimelineLoad(generation)) return;
      setState(() {
        _capsules = offline ? _visibleCapsules(id, cached) : [];
        _capsuleTotal = null;
        _milestoneTotal = null;
        _error = '${offline ? '离线模式 · ' : ''}${_message(error)}';
      });
    } finally {
      if (_isCurrentTimelineLoad(generation)) {
        setState(() => _loading = false);
        _checkTimelineAfterLayout();
      }
    }
  }

  Future<void> _createTimeline({Timeline? current}) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      isDismissible: false,
      enableDrag: false,
      builder: (_) => TimelineEditorSheet(
        timeline: current,
        save: (name, date) async {
          if (current == null) {
            final created = await widget.api.createTimeline(name, date);
            _selectedTimelineId = created.id;
          } else {
            await widget.api.updateTimeline(
              current.id,
              name: name,
              startDate: date,
            );
          }
        },
      ),
    );
    if (saved == true && mounted) await _reload();
  }

  Future<void> _manageTimelines() async {
    String? settingsId;
    var showingPeople = false;
    var busy = false;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => StatefulBuilder(
        builder: (sheetContext, setSheetState) {
          final timeline = _timelines
              .where(
                (item) =>
                    item.id == settingsId &&
                    (item.role == 'owner' || item.role == 'editor'),
              )
              .firstOrNull;
          final theme = Theme.of(sheetContext);

          void back() => setSheetState(() {
            if (showingPeople) {
              showingPeople = false;
            } else {
              settingsId = null;
            }
          });

          Future<void> run(Future<void> Function() action) async {
            if (busy) return;
            setSheetState(() => busy = true);
            try {
              await action();
            } finally {
              if (sheetContext.mounted) {
                setSheetState(() {
                  busy = false;
                  if (!_timelines.any(
                    (item) =>
                        item.id == settingsId &&
                        (item.role == 'owner' || item.role == 'editor'),
                  )) {
                    settingsId = null;
                    showingPeople = false;
                  }
                });
              }
            }
          }

          return PopScope<void>(
            canPop: timeline == null,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop && timeline != null && !busy) back();
            },
            child: SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.78,
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          if (timeline != null)
                            IconButton(
                              tooltip: '返回',
                              onPressed: busy ? null : back,
                              icon: const Icon(Icons.arrow_back),
                            ),
                          Expanded(
                            child: Text(
                              timeline == null
                                  ? '时间线管理'
                                  : showingPeople
                                  ? '成员与邀请'
                                  : timeline.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleLarge,
                            ),
                          ),
                          if (timeline == null)
                            IconButton(
                              tooltip: '新建时间线',
                              onPressed: () => run(() => _createTimeline()),
                              icon: const Icon(Icons.add_circle_outline),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Flexible(
                        child: ListView(
                          padding: EdgeInsets.zero,
                          shrinkWrap: true,
                          children: [
                            if (timeline == null) ...[
                              if (_timelines.isEmpty)
                                const Padding(
                                  padding: EdgeInsets.symmetric(vertical: 16),
                                  child: Text('还没有时间线'),
                                ),
                              for (final item in _timelines)
                                ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  title: Text(item.name),
                                  subtitle: Text(
                                    item.archived
                                        ? '已归档'
                                        : _timelineTimingLabel(item),
                                  ),
                                  leading: Icon(
                                    item.archived
                                        ? Icons.inventory_2_outlined
                                        : Icons.timeline,
                                    color: item.id == _selectedTimelineId
                                        ? theme.colorScheme.primary
                                        : null,
                                  ),
                                  trailing:
                                      item.role == 'owner' ||
                                          item.role == 'editor'
                                      ? IconButton(
                                          tooltip: '${item.name}的设置',
                                          onPressed: busy
                                              ? null
                                              : () => setSheetState(() {
                                                  settingsId = item.id;
                                                }),
                                          icon: const Icon(Icons.more_horiz),
                                        )
                                      : Text(switch (item.role) {
                                          'editor' => '编辑者',
                                          'viewer' => '查看者',
                                          _ => '成员',
                                        }),
                                  onTap: item.archived || busy
                                      ? null
                                      : () {
                                          Navigator.pop(sheetContext);
                                          _selectTimeline(item.id);
                                        },
                                ),
                            ] else if (showingPeople) ...[
                              ListTile(
                                leading: const Icon(Icons.people_outline),
                                title: const Text('成员管理'),
                                subtitle: const Text('查看成员、调整权限'),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: busy
                                    ? null
                                    : () => run(
                                        () => _manageTimelineMembers(timeline),
                                      ),
                              ),
                              if (timeline.role == 'owner')
                                ListTile(
                                  leading: const Icon(Icons.link_outlined),
                                  title: const Text('邀请记录'),
                                  subtitle: const Text('查看或撤销邀请'),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap: busy
                                      ? null
                                      : () => run(
                                          () => _manageTimelineInvitations(
                                            timeline,
                                          ),
                                        ),
                                ),
                              if (!timeline.archived &&
                                  timeline.role == 'owner')
                                ListTile(
                                  leading: const Icon(
                                    Icons.person_add_outlined,
                                  ),
                                  title: const Text('邀请家人'),
                                  subtitle: const Text('创建新的邀请口令'),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap: busy
                                      ? null
                                      : () =>
                                            run(() => _inviteFamily(timeline)),
                                ),
                            ] else ...[
                              if (timeline.role == 'owner') ...[
                                if (timeline.archived)
                                  ListTile(
                                    leading: const Icon(
                                      Icons.unarchive_outlined,
                                    ),
                                    title: const Text('恢复时间线'),
                                    subtitle: const Text('将这条时间线放回常用列表'),
                                    onTap: busy
                                        ? null
                                        : () => run(() async {
                                            try {
                                              await widget.api.updateTimeline(
                                                timeline.id,
                                                archived: false,
                                              );
                                              if (mounted) await _reload();
                                            } catch (error) {
                                              if (mounted) _showError(error);
                                            }
                                          }),
                                  ),
                                ListTile(
                                  leading: const Icon(Icons.edit_outlined),
                                  title: const Text('基本信息'),
                                  subtitle: const Text('修改名称和开始日期'),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap: busy
                                      ? null
                                      : () => run(
                                          () => _createTimeline(
                                            current: timeline,
                                          ),
                                        ),
                                ),
                                ListTile(
                                  leading: const Icon(Icons.people_outline),
                                  title: const Text('成员与邀请'),
                                  subtitle: const Text('管理成员和邀请口令'),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap: busy
                                      ? null
                                      : () => setSheetState(
                                          () => showingPeople = true,
                                        ),
                                ),
                                ListTile(
                                  leading: const Icon(
                                    Icons.photo_library_outlined,
                                  ),
                                  title: const Text('AI 相册'),
                                  subtitle: const Text('关联相册人物'),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap: busy
                                      ? null
                                      : () => run(
                                          () => _manageAIAlbumPeople(timeline),
                                        ),
                                ),
                              ],
                              ListTile(
                                leading: const Icon(Icons.delete_outline),
                                title: const Text('回收站'),
                                subtitle: Text(
                                  timeline.archived
                                      ? '查看已删除的胶囊'
                                      : '查看、编辑或恢复已删除的胶囊',
                                ),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: busy
                                    ? null
                                    : () => run(
                                        () => _showCapsuleTrash(timeline),
                                      ),
                              ),
                              if (timeline.role == 'owner') ...[
                                const Divider(),
                                ListTile(
                                  leading: const Icon(Icons.delete_outline),
                                  title: const Text('删除时间线'),
                                  textColor: theme.colorScheme.error,
                                  iconColor: theme.colorScheme.error,
                                  onTap: busy
                                      ? null
                                      : () => run(
                                          () => _deleteTimeline(timeline),
                                        ),
                                ),
                              ],
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _inviteFamily(Timeline timeline) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) =>
              TimelineInvitePage(api: widget.api, timeline: timeline),
        ),
      );

  Future<void> _manageTimelineMembers(Timeline timeline) async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => TimelineMembersPage(
          api: widget.api,
          timeline: timeline,
          userId: '${widget.user['id']}',
        ),
      ),
    );
    if (changed == true && mounted) await _reload();
  }

  Future<void> _manageTimelineInvitations(Timeline timeline) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) =>
              TimelineInvitationsPage(api: widget.api, timeline: timeline),
        ),
      );

  Future<void> _manageAIAlbumPeople(Timeline timeline) async {
    try {
      final Map<String, dynamic> result;
      try {
        result = await widget.api.timelineAIPeople(timeline.id);
      } on ClaraApiException catch (error) {
        if (error.statusCode != 409 && error.statusCode != 503) rethrow;
        await _offerInstanceSetup(InstanceSettingSection.album, error.message);
        return;
      }
      final people = (result['items'] as List? ?? const [])
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
      final selected = (result['boundPersonIds'] as List? ?? const [])
          .whereType<num>()
          .map((item) => item.toInt())
          .toSet();
      if (!mounted) return;
      final saved = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => TimelineAlbumPeoplePage(
            api: widget.api,
            timeline: timeline,
            people: people,
            initialSelection: selected,
          ),
        ),
      );
      if (saved == true && mounted) {
        _showInfo('已更新「${timeline.name}」的相册人物关联。');
      }
    } catch (error) {
      if (mounted) _showError(error);
    }
  }

  Future<void> _deleteTimeline(Timeline timeline) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
                child: Text(
                  '删除「${timeline.name}」',
                  style: Theme.of(sheetContext).textTheme.titleLarge,
                ),
              ),
              if (!timeline.archived)
                ListTile(
                  leading: const Icon(Icons.archive_outlined),
                  title: const Text('归档'),
                  subtitle: const Text(
                    '保留内容，可从时间线管理恢复。本时间线的胶囊会从合集移除，旧邀请和绑定此时间线的旧链接会失效。',
                  ),
                  onTap: () => Navigator.pop(sheetContext, 'archive'),
                ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                iconColor: Theme.of(sheetContext).colorScheme.error,
                textColor: Theme.of(sheetContext).colorScheme.error,
                title: const Text('彻底删除'),
                subtitle: const Text('永久删除时间线、胶囊和评论，无法恢复。'),
                onTap: () => Navigator.pop(sheetContext, 'delete'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(sheetContext),
                child: const Text('取消'),
              ),
            ],
          ),
        ),
      ),
    );
    if (action == null || !mounted) return;
    try {
      if (action == 'archive') {
        await widget.api.updateTimeline(timeline.id, archived: true);
      } else {
        if (timeline.name.isEmpty) {
          _showInfo('请先为这条时间线设置名称，再彻底删除。');
          return;
        }
        final deleted = await showModalBottomSheet<bool>(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          isDismissible: false,
          enableDrag: false,
          builder: (_) => TimelineDeleteSheet(
            timeline: timeline,
            remove: (name) =>
                widget.api.deleteTimeline(timeline.id, confirmName: name),
          ),
        );
        if (deleted != true) return;
      }
      if (mounted) await _reload();
    } catch (error) {
      if (mounted) _showError(error);
    }
  }

  Future<void> _offerInstanceSetup(
    InstanceSettingSection feature,
    String reason,
  ) async {
    if (!mounted) return;
    final openSettings = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('需要配置 ${feature.title}'),
        content: Text(reason),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('下次再说'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('立即去配置'),
          ),
        ],
      ),
    );
    if (mounted && openSettings == true) {
      await _settings(initialSection: feature);
    }
  }

  Future<void> _chooseMediaSource(
    Timeline? timeline,
    CapsuleDraftMedia draft,
    DateTime eventDate,
  ) async {
    if (draft.picking) return;
    FocusManager.instance.primaryFocus?.unfocus();
    draft.setPicking(true);
    try {
      await _showMediaSourcePicker(timeline, draft, eventDate);
    } finally {
      draft.setPicking(false);
    }
  }

  Future<void> _showMediaSourcePicker(
    Timeline? timeline,
    CapsuleDraftMedia draft,
    DateTime eventDate,
  ) async {
    final source = await showFSheet<String>(
      context: context,
      side: FLayout.btt,
      builder: (context) => Material(
        color: Theme.of(context).colorScheme.surface,
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ListTile(
                title: Text('添加素材'),
                subtitle: Text('选择素材来源，之后还可以拖动调整顺序'),
              ),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: const Text('本地上传'),
                subtitle: const Text('从设备选择照片或视频'),
                onTap: () => Navigator.pop(context, 'local'),
              ),
              ListTile(
                leading: const Icon(Icons.cloud_outlined),
                title: const Text('WebDAV 目录上传'),
                subtitle: const Text('从已配置的 WebDAV 地址选择目录'),
                onTap: () => Navigator.pop(context, 'webdav'),
              ),
              ListTile(
                leading: const Icon(Icons.auto_awesome_mosaic_outlined),
                title: const Text('AI 相册上传'),
                subtitle: const Text('仅使用已配置并开启的飞牛 NAS AI 相册'),
                onTap: () => Navigator.pop(context, 'ai-album'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || source == null) return;
    if (source == 'local') {
      await _pickLocalMedia(draft);
    } else if (source == 'webdav') {
      await _pickWebDAVMedia(timeline, draft, eventDate);
    } else {
      await _pickAIAlbumMedia(timeline, draft, eventDate);
    }
  }

  Future<void> _pickAIAlbumMedia(
    Timeline? timeline,
    CapsuleDraftMedia draft,
    DateTime eventDate,
  ) async {
    if (timeline == null) {
      _showInfo('请先创建一条时间线。');
      return;
    }
    try {
      final List<Map<String, dynamic>> people;
      try {
        people = await widget.api.aiAlbumPeople(timeline.id);
      } on ClaraApiException catch (error) {
        if (error.statusCode != 409 && error.statusCode != 503) rethrow;
        await _offerInstanceSetup(InstanceSettingSection.album, error.message);
        return;
      }
      if (!mounted) return;
      if (people.isEmpty) {
        _showInfo('当前时间线还没有关联人物，请让时间线所有者先到「时间线管理」中关联。');
        return;
      }
      if (!mounted) return;
      final person = await showFSheet<Map<String, dynamic>>(
        context: context,
        side: FLayout.btt,
        builder: (context) => Material(
          color: Theme.of(context).colorScheme.surface,
          child: SafeArea(
            child: ListView(
              shrinkWrap: true,
              children: [
                const ListTile(
                  title: Text('选择相册人物'),
                  subtitle: Text('只显示已绑定到当前时间线的人物'),
                ),
                for (final item in people)
                  ListTile(
                    leading: const CircleAvatar(
                      child: Icon(Icons.face_outlined),
                    ),
                    title: Text('${item['name']}'),
                    subtitle: Text('${item['mediaCount']} 项素材'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.pop(context, item),
                  ),
              ],
            ),
          ),
        ),
      );
      if (person == null || !mounted) return;
      final personId = (person['id'] as num).toInt();
      final api = widget.api;
      final selected = await showAIAlbumGallery(
        context,
        api: api,
        timelineId: timeline.id,
        personId: personId,
        personName: '${person['name']}',
        initialDate: eventDate,
        cacheScope: widget.offlineStore.mediaCacheScope,
      );
      if (!mounted || selected == null) return;
      for (final asset in selected) {
        draft.addImport(
          name: asset.name,
          isVideo: asset.isVideo,
          previewAsset: asset,
          import: (onProgress, cancelled) async {
            final items = await api.importAIAlbum(
              timelineId: timeline.id,
              personId: personId,
              mediaIds: [asset.mediaId],
              onProgress: onProgress,
              cancelled: cancelled,
            );
            return _importedMediaId(items);
          },
        );
      }
    } catch (error) {
      _showError(error);
    }
  }

  Future<void> _pickWebDAVMedia(
    Timeline? timeline,
    CapsuleDraftMedia draft,
    DateTime eventDate,
  ) async {
    if (timeline == null) {
      _showInfo('请先创建一条时间线。');
      return;
    }
    try {
      final sources = await widget.api.webDAVSources();
      if (sources.isEmpty) {
        await _offerInstanceSetup(
          InstanceSettingSection.webdav,
          '需要管理员添加并启用至少一个 WebDAV 来源，才能从远端目录选择素材。',
        );
        return;
      }
      if (!mounted) return;
      final api = widget.api;
      final selected = await showWebDavGallery(
        context,
        api: api,
        sources: sources.map(WebDavGallerySource.fromMap).toList(),
        cacheScope: widget.offlineStore.mediaCacheScope,
        initialDate: eventDate,
        bookmarks: widget.offlineStore.webDavBookmarks,
        saveBookmarks: widget.offlineStore.saveWebDavBookmarks,
      );
      if (!mounted || selected == null) return;
      for (final asset in selected) {
        draft.addImport(
          name: asset.name,
          isVideo: asset.isVideo,
          previewAsset: asset,
          import: (onProgress, cancelled) async {
            final items = await api.importWebDAV(
              sourceId: asset.source.id,
              timelineId: timeline.id,
              paths: [asset.id],
              onProgress: onProgress,
              cancelled: cancelled,
            );
            return _importedMediaId(items);
          },
        );
      }
    } catch (error) {
      _showError(error);
    }
  }

  Future<void> _pickLocalMedia(CapsuleDraftMedia draft) async {
    try {
      if (Platform.isAndroid) {
        try {
          final selection = await showLocalGallery(context);
          if (!mounted || selection == null) return;
          final assets = selection.useSystemPicker
              ? await pickSystemGallery()
              : selection.assets;
          if (!mounted || assets == null) return;
          for (final asset in assets) {
            draft.addLocal(
              name: asset.name,
              isVideo: asset.isVideo,
              open: () async => (await exportLocalGalleryAsset(asset)).path,
              thumbnail: localGalleryThumbnail(
                asset.id,
                size: 240,
              ).then((value) => value, onError: (Object _) => null),
              temporary: true,
            );
          }
          return;
        } on MissingPluginException {
          // The generic picker still works without the Android gallery bridge.
        }
      }
      final result = await FilePicker.platform.pickFiles(
        type: FileType.media,
        allowMultiple: true,
        withData: false,
      );
      if (result == null || !mounted) return;
      for (final file in result.files) {
        draft.addLocal(
          name: file.name,
          isVideo: _isVideoFile(file.name),
          open: () async => file.path,
          previewPath: file.path,
        );
      }
    } catch (error) {
      _showError(error);
    }
  }

  String _importedMediaId(List<Map<String, dynamic>> items) {
    final id = items.singleOrNull?['id'];
    if (id is String && id.isNotEmpty) return id;
    throw const FormatException('服务端没有返回导入的素材');
  }

  bool _isVideoFile(String name) => RegExp(
    r'\.(mp4|m4v|mov|mkv|webm|avi|3gp|mpeg|mpg|mts|m2ts)$',
    caseSensitive: false,
  ).hasMatch(name);

  Future<void> _showDraftMediaPreview(
    CapsuleDraftMedia draft,
    String key,
  ) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final items = draft.items;
    final initial = items.indexWhere((item) => item.key == key);
    if (initial < 0 || !mounted) return;
    final assets = items.map(_CapsuleDraftPreviewAsset.new).toList();
    final sourceMedia = WebDavGalleryMedia(
      widget.api,
      cacheScope: widget.offlineStore.mediaCacheScope,
    );
    final sourceAssets = assets
        .map((asset) => asset.item.previewAsset)
        .whereType<WebDavGalleryAsset>()
        .where((asset) => asset.source.id.isNotEmpty)
        .toList();
    unawaited(sourceMedia.refreshHls(sourceAssets));
    try {
      await showGalleryPreview<_CapsuleDraftPreviewAsset>(
        context,
        assets: assets,
        initial: initial,
        titleBuilder: (asset) => _shortMediaName(asset.item.name),
        buildMedia: (context, asset, active) {
          final item = asset.item;
          final source = item.previewAsset;
          if (source != null &&
              (source.source.id.isNotEmpty ||
                  (item.mediaId == null &&
                      source.source.previewEnabled != false))) {
            return ListenableBuilder(
              listenable: draft,
              builder: (context, _) => _withDraftPreviewStatus(
                item,
                sourceMedia.preview(context, source, active),
              ),
            );
          }
          if (source?.source.id.isEmpty == true &&
              source?.source.previewEnabled == false &&
              item.mediaId == null) {
            return ListenableBuilder(
              listenable: draft,
              builder: (context, _) => _withDraftPreviewStatus(
                item,
                const Center(
                  child: Text(
                    '此素材来源暂不支持预览，导入完成后即可查看。',
                    style: TextStyle(color: Colors.white),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            );
          }
          return ListenableBuilder(
            listenable: draft,
            builder: (context, _) =>
                _draftMediaPreviewContent(context, item, active),
          );
        },
      );
    } finally {
      sourceMedia.dispose();
    }
  }

  Widget _draftMediaPreviewContent(
    BuildContext context,
    DraftMediaItem item,
    bool active,
  ) {
    final localPath = item.localPath ?? item.previewPath;
    final mediaId = item.mediaId;
    Widget content;
    if (localPath != null) {
      if (item.isVideo && active) {
        content = GalleryVideoPreview(
          key: ValueKey(localPath),
          createController: () => VideoPlayerController.file(File(localPath)),
          poster: item.thumbnail == null
              ? null
              : FutureBuilder<Uint8List?>(
                  future: item.thumbnail,
                  builder: (context, snapshot) => snapshot.data == null
                      ? const SizedBox.shrink()
                      : Image.memory(snapshot.data!, fit: BoxFit.contain),
                ),
        );
      } else if (!item.isVideo) {
        content = InteractiveViewer(
          minScale: .75,
          maxScale: 5,
          child: Image.file(
            File(localPath),
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => const Icon(
              Icons.broken_image_outlined,
              color: Colors.white,
              size: 48,
            ),
          ),
        );
      } else {
        content = FutureBuilder<Uint8List?>(
          future: item.thumbnail,
          builder: (context, snapshot) => snapshot.data == null
              ? const Center(
                  child: Icon(
                    Icons.play_circle_outline,
                    size: 52,
                    color: Colors.white,
                  ),
                )
              : Image.memory(snapshot.data!, fit: BoxFit.contain),
        );
      }
    } else if (mediaId != null && item.status == DraftMediaStatus.ready) {
      content = CapsuleMediaContentPreview(
        api: widget.api,
        mediaId: mediaId,
        cacheScope: widget.offlineStore.mediaCacheScope,
        active: active,
      );
    } else if (item.thumbnail != null) {
      content = FutureBuilder<Uint8List?>(
        future: item.thumbnail,
        builder: (context, snapshot) {
          final thumbnail = snapshot.data;
          if (thumbnail == null) {
            return const Center(
              child: CircularProgressIndicator(color: Colors.white),
            );
          }
          final image = Image.memory(thumbnail, fit: BoxFit.contain);
          return item.isVideo
              ? Stack(
                  fit: StackFit.expand,
                  children: [
                    image,
                    const Center(
                      child: Icon(
                        Icons.play_circle_outline,
                        size: 56,
                        color: Colors.white,
                      ),
                    ),
                  ],
                )
              : InteractiveViewer(minScale: .75, maxScale: 5, child: image);
        },
      );
    } else if (item.status == DraftMediaStatus.failed) {
      content = Center(
        child: Text(
          item.error ?? '素材添加失败',
          style: const TextStyle(color: Colors.white),
          textAlign: TextAlign.center,
        ),
      );
    } else {
      content = const Center(
        child: CircularProgressIndicator(color: Colors.white),
      );
    }
    return _withDraftPreviewStatus(item, content);
  }

  Widget _withDraftPreviewStatus(DraftMediaItem item, Widget content) {
    final status = item.status == DraftMediaStatus.failed
        ? item.error ?? item.statusLabel
        : item.statusLabel;
    return Stack(
      fit: StackFit.expand,
      children: [
        content,
        if (status.isNotEmpty)
          Positioned(
            left: 16,
            right: 16,
            bottom: 20,
            child: Center(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Text(
                    status,
                    style: const TextStyle(color: Colors.white),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _draftMediaPicker(
    Timeline? timeline,
    CapsuleDraftMedia draft,
    DateTime eventDate, {
    required _CapsuleCopyDraft copy,
    required StateSetter updateCopy,
  }) => ListenableBuilder(
    listenable: draft,
    builder: (context, _) {
      final items = draft.items;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (items.isNotEmpty) ...[
            Padding(
              key: copy.mediaKey,
              padding: const EdgeInsets.only(top: 8, bottom: 8),
              child: Text(copy.selecting ? '选择参考素材' : '素材 · 长按拖动排序'),
            ),
            ClaraMediaGrid(
              keys: [for (final item in items) item.key],
              media: {for (final item in items) item.key: item},
              api: widget.api,
              cacheScope: widget.offlineStore.mediaCacheScope,
              onReorder: draft.reorder,
              onRemove: draft.remove,
              onPreview: (key) => _showDraftMediaPreview(draft, key),
              onRetry: draft.retry,
              selectedForCopy: copy.selecting ? copy.selected : null,
              onCopyToggle: copy.generating
                  ? null
                  : (id) => updateCopy(() {
                      if (copy.selected.remove(id)) return;
                      if (copy.selected.length < 4) copy.selected.add(id);
                    }),
            ),
            const SizedBox(height: 8),
          ],
          if (!copy.selecting)
            OutlinedButton.icon(
              onPressed: draft.picking
                  ? null
                  : () => _chooseMediaSource(timeline, draft, eventDate),
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: const Text('添加素材'),
            ),
        ],
      );
    },
  );

  Widget _accessibleTextField({
    required String label,
    required TextEditingController controller,
    required FocusNode focusNode,
    required int maxLength,
    int maxLines = 1,
    bool autofocus = false,
  }) {
    return ClaraAccessibleTextField(
      label: label,
      controller: controller,
      focusNode: focusNode,
      maxLength: maxLength,
      maxLines: maxLines,
      autofocus: autofocus,
    );
  }

  Future<DateTime?> _pickCapsuleDate(
    BuildContext context,
    DateTime initialDate,
  ) {
    FocusScope.of(context).unfocus();
    final firstDate = DateTime(1900);
    final current = DateUtils.dateOnly(initialDate);
    final today = DateUtils.dateOnly(DateTime.now());
    return showDatePicker(
      context: context,
      initialDate: current.isBefore(firstDate) ? firstDate : current,
      firstDate: firstDate,
      lastDate: current.isAfter(today) ? current : today,
      initialEntryMode: DatePickerEntryMode.calendarOnly,
      helpText: '选择发生日期',
      confirmText: '确认日期',
    );
  }

  Future<List<CapsuleLocation>> _recentLocations(String timelineId) async {
    try {
      return await widget.api
          .recentCapsuleLocations(timelineId)
          .timeout(const Duration(seconds: 8));
    } on ClaraApiException catch (error) {
      if (error.statusCode != HttpStatus.notFound) rethrow;
    } catch (error) {
      if (!_isNetworkUnavailable(error)) rethrow;
    }
    final cached = _selectedTimelineId == timelineId
        ? List<CapsuleItem>.of(_capsules)
        : (await widget.offlineStore.capsules(timelineId))
              .map(CapsuleItem.fromJson)
              .toList();
    int date(CapsuleItem item) =>
        item.createdAt ?? item.eventDate?.millisecondsSinceEpoch ?? 0;
    cached.sort((a, b) {
      final byDate = date(b).compareTo(date(a));
      return byDate == 0 ? b.id.compareTo(a.id) : byDate;
    });
    final seen = <String>{};
    return cached
        .where((item) => !item.deleted)
        .take(7)
        .map((item) => item.location)
        .whereType<CapsuleLocation>()
        .where((location) => seen.add(location.dedupKey))
        .toList();
  }

  Widget _locationField(
    BuildContext context, {
    required String timelineId,
    required CapsuleLocation? location,
    required ValueChanged<CapsuleLocation?> onChanged,
  }) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: Icon(
      Icons.place_outlined,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
    title: Text(
      location?.displayName ?? '添加地点',
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      semanticsLabel: location == null ? '添加地点' : '地点 ${location.displayName}',
    ),
    trailing: const Icon(Icons.chevron_right),
    onTap: () async {
      final selected = await showCapsuleLocationPicker(
        context,
        current: location,
        recent: _recentLocations(timelineId),
      );
      if (context.mounted && selected != null) onChanged(selected.location);
    },
  );

  Future<void> _createCapsule() async {
    const newDraft = '';
    if (!_openCapsuleEditors.add(newDraft)) return;
    try {
      await _showCreateCapsule();
    } finally {
      _openCapsuleEditors.remove(newDraft);
    }
  }

  void _scrollToCopySection(GlobalKey key) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = key.currentContext;
      if (target != null) {
        unawaited(
          Scrollable.ensureVisible(
            target,
            duration: const Duration(milliseconds: 240),
          ),
        );
      }
    });
  }

  void _enterCopySelection(
    _CapsuleCopyDraft copy,
    CapsuleDraftMedia media,
    StateSetter update,
  ) {
    update(() {
      copy.selected.retainAll(
        media.items.where(_copyMediaReady).map((item) => item.mediaId!),
      );
      copy.selecting = true;
    });
    _scrollToCopySection(copy.mediaKey);
  }

  Widget _aiCopyControls(
    BuildContext context,
    _CapsuleCopyDraft copy,
    CapsuleDraftMedia media,
    TextEditingController title,
    TextEditingController body,
    StateSetter update,
  ) => Column(
    key: copy.previewKey,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (copy.preview case final preview? when !copy.selecting)
        Card(
          margin: const EdgeInsets.only(bottom: 8),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('AI 文案预览', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                SelectableText(preview),
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton(
                      onPressed: copy.generating
                          ? null
                          : () => update(() {
                              body.text = preview.characters
                                  .take(3000)
                                  .toString();
                              copy.preview = null;
                              copy.selected.clear();
                            }),
                      child: const Text('采用文案'),
                    ),
                    OutlinedButton(
                      onPressed: copy.generating
                          ? null
                          : () => _requestCapsuleCopy(
                              context,
                              copy,
                              title,
                              body,
                              copy.lastMedia
                                  .where(
                                    (id) => media.items.any(
                                      (item) =>
                                          item.mediaId == id &&
                                          _copyMediaReady(item),
                                    ),
                                  )
                                  .toList(),
                              update,
                            ),
                      child: Text(copy.generating ? '生成中…' : '重新生成'),
                    ),
                    if (media.items.any(_copyMediaReady))
                      TextButton(
                        onPressed: copy.generating
                            ? null
                            : () {
                                _enterCopySelection(copy, media, update);
                              },
                        child: const Text('调整素材'),
                      ),
                    TextButton(
                      onPressed: copy.generating
                          ? null
                          : () => update(() {
                              copy.preview = null;
                            }),
                      child: const Text('关闭预览'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        )
      else if (!copy.selecting)
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: copy.generating
                ? null
                : () {
                    FocusScope.of(context).unfocus();
                    if (media.items.any(_copyMediaReady)) {
                      _enterCopySelection(copy, media, update);
                    } else {
                      unawaited(
                        _requestCapsuleCopy(
                          context,
                          copy,
                          title,
                          body,
                          const [],
                          update,
                        ),
                      );
                    }
                  },
            icon: const Icon(Icons.auto_awesome_outlined),
            label: Text(copy.generating ? '生成中…' : 'AI 生成文案'),
          ),
        ),
    ],
  );

  bool _copyMediaReady(DraftMediaItem item) =>
      item.status == DraftMediaStatus.ready && item.mediaId != null;

  Widget _capsuleCopyFooter(
    BuildContext context,
    _CapsuleCopyDraft copy,
    CapsuleDraftMedia media,
    TextEditingController title,
    TextEditingController body,
    StateSetter update,
  ) => ListenableBuilder(
    listenable: Listenable.merge([media, title, body]),
    builder: (context, _) {
      final selected = media.items
          .where(_copyMediaReady)
          .map((item) => item.mediaId!)
          .where(copy.selected.contains)
          .toSet()
          .toList();
      final hasText =
          title.text.trim().isNotEmpty || body.text.trim().isNotEmpty;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '选中的照片和视频画面会发给 AI 服务。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                onPressed: copy.generating || selected.isEmpty
                    ? null
                    : () => _requestCapsuleCopy(
                        context,
                        copy,
                        title,
                        body,
                        selected,
                        update,
                      ),
                child: Text(
                  copy.generating ? '生成中…' : '生成文案 · 已选 ${selected.length}/4',
                ),
              ),
              if (hasText)
                TextButton(
                  onPressed: copy.generating
                      ? null
                      : () => _requestCapsuleCopy(
                          context,
                          copy,
                          title,
                          body,
                          const [],
                          update,
                        ),
                  child: const Text('仅用文字'),
                ),
              TextButton(
                onPressed: copy.generating
                    ? null
                    : () {
                        update(() => copy.selecting = false);
                        _scrollToCopySection(copy.previewKey);
                      },
                child: const Text('返回'),
              ),
            ],
          ),
        ],
      );
    },
  );

  Future<void> _requestCapsuleCopy(
    BuildContext context,
    _CapsuleCopyDraft copy,
    TextEditingController title,
    TextEditingController body,
    List<String> mediaIds,
    StateSetter update,
  ) async {
    if (copy.generating) return;
    final text = [
      title.text.trim(),
      body.text.trim(),
    ].where((value) => value.isNotEmpty).join('\n');
    update(() => copy.generating = true);
    try {
      if (text.isEmpty && mediaIds.isEmpty) {
        await widget.api.checkCopyConfigured();
        if (context.mounted) _showInfo('请填写标题、正文或等待附件添加完成。');
        return;
      }
      final generated = await widget.api.generateCopy(text, mediaIds: mediaIds);
      if (!context.mounted) return;
      if (generated.trim().isEmpty) {
        _showInfo('模型未返回文案，请重试。');
        return;
      }
      update(() {
        copy.preview = generated;
        copy.lastMedia = List.of(mediaIds);
        copy.selecting = false;
      });
      _scrollToCopySection(copy.previewKey);
    } on ClaraApiException catch (error) {
      if (!context.mounted) return;
      if (error.statusCode == 409) {
        await _offerInstanceSetup(InstanceSettingSection.copy, error.message);
      } else {
        _showError(error);
      }
    } catch (error) {
      if (context.mounted) _showError(error);
    } finally {
      if (context.mounted) update(() => copy.generating = false);
    }
  }

  Future<void> _showCreateCapsule() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final timeline = _currentTimeline;
    if (timeline == null) {
      _showInfo('请先创建一条时间线。');
      await _createTimeline();
      return;
    }
    late TextEditingController title;
    late TextEditingController body;
    late FocusNode titleFocus;
    late FocusNode bodyFocus;
    var eventDate = _capsuleDraftDate ?? DateTime.now();
    var milestone = _capsuleDraftMilestone;
    var location = _capsuleDraftLocation;
    var share = _capsuleDraftShare?.timelineId == timeline.id
        ? _capsuleDraftShare?.collection
        : null;
    final copy = _CapsuleCopyDraft();
    final created = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) => _CapsuleDraftSheet(
        initialTitle: _capsuleDraftTitle,
        initialBody: _capsuleDraftBody,
        builder:
            (context, draftTitle, draftBody, draftTitleFocus, draftBodyFocus) {
              title = draftTitle;
              body = draftBody;
              titleFocus = draftTitleFocus;
              bodyFocus = draftBodyFocus;
              return Padding(
                padding: EdgeInsets.only(
                  bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
                ),
                child: StatefulBuilder(
                  builder: (context, setDialogState) => Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 560),
                      child: SizedBox(
                        height: MediaQuery.sizeOf(context).height * .88,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      '记录一个胶囊',
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleLarge,
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: '关闭并保留草稿内容',
                                    onPressed: copy.generating
                                        ? null
                                        : () => Navigator.pop(
                                            sheetContext,
                                            false,
                                          ),
                                    icon: const Icon(Icons.close),
                                  ),
                                ],
                              ),
                            ),
                            Expanded(
                              child: SingleChildScrollView(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    _accessibleTextField(
                                      label: '标题',
                                      controller: title,
                                      focusNode: titleFocus,
                                      maxLength: 100,
                                    ),
                                    const SizedBox(height: 10),
                                    _accessibleTextField(
                                      label: '写下这一刻',
                                      controller: body,
                                      focusNode: bodyFocus,
                                      maxLength: 3000,
                                      maxLines: 4,
                                    ),
                                    _aiCopyControls(
                                      context,
                                      copy,
                                      _newCapsuleMedia,
                                      title,
                                      body,
                                      setDialogState,
                                    ),
                                    ListTile(
                                      contentPadding: EdgeInsets.zero,
                                      leading: const Icon(Icons.event_outlined),
                                      title: const Text('发生日期'),
                                      subtitle: Text(_dateLabel(eventDate)),
                                      onTap: () async {
                                        final selected = await _pickCapsuleDate(
                                          sheetContext,
                                          eventDate,
                                        );
                                        if (selected != null) {
                                          setDialogState(
                                            () => eventDate = selected,
                                          );
                                        }
                                      },
                                    ),
                                    CheckboxListTile(
                                      contentPadding: EdgeInsets.zero,
                                      value: milestone,
                                      title: const Text('标记为里程碑'),
                                      secondary: const Icon(
                                        Icons.star_outline,
                                        color: Colors.amber,
                                      ),
                                      onChanged: (value) => setDialogState(
                                        () => milestone = value ?? false,
                                      ),
                                    ),
                                    _draftMediaPicker(
                                      timeline,
                                      _newCapsuleMedia,
                                      eventDate,
                                      copy: copy,
                                      updateCopy: setDialogState,
                                    ),
                                    _locationField(
                                      context,
                                      timelineId: timeline.id,
                                      location: location,
                                      onChanged: (value) => setDialogState(
                                        () => location = value,
                                      ),
                                    ),
                                    CapsuleShareDestinationField(
                                      api: widget.api,
                                      selected: share,
                                      onChanged: (value) =>
                                          setDialogState(() => share = value),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.fromLTRB(
                                20,
                                10,
                                20,
                                16,
                              ),
                              child: copy.selecting
                                  ? _capsuleCopyFooter(
                                      context,
                                      copy,
                                      _newCapsuleMedia,
                                      title,
                                      body,
                                      setDialogState,
                                    )
                                  : ListenableBuilder(
                                      listenable: _newCapsuleMedia,
                                      builder: (context, _) =>
                                          ValueListenableBuilder<
                                            TextEditingValue
                                          >(
                                            valueListenable: title,
                                            builder: (context, value, _) =>
                                                FilledButton.icon(
                                                  onPressed:
                                                      copy.generating ||
                                                          !_newCapsuleMedia
                                                              .canSave ||
                                                          value.text
                                                              .trim()
                                                              .isEmpty
                                                      ? null
                                                      : () => Navigator.pop(
                                                          sheetContext,
                                                          true,
                                                        ),
                                                  icon: const Icon(
                                                    Icons.publish_outlined,
                                                  ),
                                                  label: const Text('发布胶囊'),
                                                  style: FilledButton.styleFrom(
                                                    minimumSize:
                                                        const Size.fromHeight(
                                                          50,
                                                        ),
                                                  ),
                                                ),
                                          ),
                                    ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
      ),
    );
    if (!mounted) return;
    if (created != true) {
      _capsuleDraftTitle = title.text;
      _capsuleDraftBody = body.text;
      _capsuleDraftDate = eventDate;
      _capsuleDraftMilestone = milestone;
      _capsuleDraftLocation = location;
      _capsuleDraftShare = share == null
          ? null
          : (timelineId: timeline.id, collection: share!);
    }
    if (created == true && title.text.trim().isNotEmpty) {
      final operation = widget.api.createCapsuleOperation(
        timelineId: timeline.id,
        title: title.text.trim(),
        body: body.text.trim(),
        eventDate: eventDate,
        milestone: milestone,
        location: location,
        mediaIds: _newCapsuleMedia.mediaIds,
      );
      operation['localMediaIds'] = _newCapsuleMedia.localMediaIds;
      if (share != null) operation['shareCollectionId'] = share!.id;
      await widget.offlineStore.queue(operation);
      try {
        final prepared = await _prepareLocalMedia(operation);
        await widget.api.applySyncOperation(prepared);
        await _shareSavedCapsule(prepared);
        await widget.offlineStore.complete('${operation['operationId']}');
        _newCapsuleMedia.clearAfterSave();
        _capsuleDraftTitle = '';
        _capsuleDraftBody = '';
        _capsuleDraftDate = null;
        _capsuleDraftLocation = null;
        _capsuleDraftShare = null;
        _capsuleDraftMilestone = false;
        await _reload();
        if (mounted && share == null) {
          _showInfo('胶囊已发布到「${timeline.name}」。');
        }
      } catch (error) {
        if (_isNetworkUnavailable(error) ||
            error is SocketException ||
            error is HttpException) {
          final payload = Map<String, dynamic>.from(
            operation['capsule'] as Map,
          );
          final pending = CapsuleItem.fromJson({
            ...payload,
            'pendingSync': true,
          });
          final updated = [
            pending,
            ..._capsules.where((item) => item.id != pending.id),
          ];
          await _cacheCapsules(timeline.id, [pending]);
          _newCapsuleMedia.clearAfterSave();
          _capsuleDraftTitle = '';
          _capsuleDraftBody = '';
          _capsuleDraftDate = null;
          _capsuleDraftLocation = null;
          _capsuleDraftShare = null;
          _capsuleDraftMilestone = false;
          if (mounted) {
            setState(() {
              if (_currentTimeline?.id == timeline.id) _capsules = updated;
              _error = '离线模式 · 修改已保存在此设备，联网后自动同步';
            });
            _showInfo('已保存在此设备，联网后自动同步。');
          }
        } else {
          await widget.offlineStore.complete('${operation['operationId']}');
          _capsuleDraftTitle = title.text;
          _capsuleDraftBody = body.text;
          _capsuleDraftDate = eventDate;
          _capsuleDraftLocation = location;
          _capsuleDraftShare = share == null
              ? null
              : (timelineId: timeline.id, collection: share!);
          _capsuleDraftMilestone = milestone;
          _showError(error);
        }
      }
    }
  }

  Future<void> _shareSavedCapsule(Map<String, dynamic> operation) async {
    final collectionId = operation['shareCollectionId'] as String?;
    if (collectionId == null) return;
    final capsuleId = operation['capsuleId'] as String;
    final capsule = operation['capsule'] as Map;
    final mediaIds = List<String>.from(capsule['mediaIds'] as List);
    final operationId = operation['operationId'] as String;
    if (!_sharingCapsuleOperations.add(operationId)) return;
    try {
      final collection = await widget.api.share(collectionId);
      if (collection.status != ShareStatus.active) {
        if (mounted) _showInfo('胶囊已保存，所选分享合集已失效。', isError: true);
        return;
      }
      if (!collection.capsuleIds.contains(capsuleId)) {
        await widget.api.updateShare(
          collectionId,
          addCapsuleIds: [capsuleId],
          mediaSelections: {capsuleId: mediaIds},
        );
      }
      if (mounted) _showInfo('胶囊已加入「${collection.name}」。');
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('胶囊已保存，加入分享合集失败：${_message(error)}'),
            action: SnackBarAction(
              label: '重试',
              onPressed: () => unawaited(_shareSavedCapsule(operation)),
            ),
          ),
        );
      }
    } finally {
      _sharingCapsuleOperations.remove(operationId);
    }
  }

  Future<void> _shareCapsule({required CapsuleItem selected}) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ShareComposer(
          api: widget.api,
          capsule: selected,
          cacheScope: widget.offlineStore.mediaCacheScope,
        ),
      ),
    );
  }

  Future<void> _shareTimeline(Timeline timeline) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ShareComposer(
          api: widget.api,
          timeline: timeline,
          cacheScope: widget.offlineStore.mediaCacheScope,
        ),
      ),
    );
  }

  void _showError(Object error) {
    if (mounted) _showInfo(_message(error), isError: true);
  }

  void _showInfo(String message, {bool isError = false}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Theme.of(context).colorScheme.error : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Image.asset('assets/clara-mark.png', width: 32, height: 32),
            const SizedBox(width: 8),
            const Text('清来 Clara'),
          ],
        ),
        actions: [
          if (_tab == 0)
            IconButton(
              tooltip: '时间线管理',
              onPressed: _manageTimelines,
              icon: const Icon(Icons.more_horiz),
            ),
        ],
      ),
      body: _tab == 0
          ? _timelineView()
          : _tab == 1
          ? _searchView()
          : _tab == 3
          ? _notificationView()
          : _profileView(),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Container(
          height: 72,
          decoration: BoxDecoration(
            color: colors.surface,
            border: Border(top: BorderSide(color: colors.outlineVariant)),
          ),
          padding: const EdgeInsets.fromLTRB(8, 7, 8, 5),
          child: Row(
            children: [
              _ClaraNavItem(
                label: '时间线',
                icon: Icons.home_outlined,
                selectedIcon: Icons.home_rounded,
                selected: _tab == 0,
                onPressed: () => _selectTab(0),
              ),
              _ClaraNavItem(
                label: '搜索',
                icon: Icons.search,
                selectedIcon: Icons.search_rounded,
                selected: _tab == 1,
                onPressed: () => _selectTab(1),
              ),
              Expanded(
                flex: 2,
                child: Semantics(
                  button: true,
                  label: '记录一个胶囊',
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 96),
                      child: FilledButton.icon(
                        onPressed: _createCapsule,
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('记录', maxLines: 1, softWrap: false),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          minimumSize: const Size(88, 48),
                          shape: const StadiumBorder(),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              _ClaraNavItem(
                label: '消息',
                icon: Icons.notifications_none_rounded,
                selectedIcon: Icons.notifications_rounded,
                selected: _tab == 3,
                badge: _notifications
                    .where((item) => item['read'] != true)
                    .length,
                onPressed: () async {
                  await _selectTab(3);
                  await _refreshNotifications();
                },
              ),
              _ClaraNavItem(
                label: '我的',
                icon: Icons.person_outline_rounded,
                selectedIcon: Icons.person_rounded,
                selected: _tab == 4,
                onPressed: () => _selectTab(4),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _selectTab(int tab) async {
    if (tab == 1) FocusManager.instance.primaryFocus?.unfocus();
    if (_tab == tab) return;
    setState(() => _tab = tab);
  }

  Widget _searchView() {
    final query = _searchQuery.trim();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Semantics(
          label: '搜索标题或内容',
          textField: true,
          child: TextField(
            controller: _searchController,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              labelText: '搜索标题或内容',
              hintText: '输入关键词',
            ),
            onChanged: _searchCapsules,
          ),
        ),
        const SizedBox(height: 12),
        if (query.isEmpty)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text('输入关键词搜索当前时间线'),
            ),
          )
        else ...[
          if (_searchError != null)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(_searchError!),
              ),
            ),
          if (_searchLoading) const LinearProgressIndicator(),
          if (!_searchLoading && _searchResults.isEmpty)
            const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text('没有找到相关胶囊'),
              ),
            ),
          if (_searchResults.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text('找到 $_searchTotal 条胶囊'),
            ),
          ..._searchResults.map(_capsuleCard),
          if (_searchNextOffset != null)
            Center(
              child: TextButton(
                onPressed: _searchLoading
                    ? null
                    : () => _searchCapsules(
                        _searchQuery,
                        offset: _searchNextOffset!,
                      ),
                child: const Text('加载更多搜索结果'),
              ),
            ),
        ],
      ],
    );
  }

  void _searchCapsules(String value, {int offset = 0}) {
    final query = value.trim();
    _searchDebounce?.cancel();
    final generation = ++_searchGeneration;
    final append = offset > 0;
    setState(() {
      _searchQuery = value;
      _searchLoading = query.isNotEmpty;
      _searchError = null;
      if (!append) {
        _searchResults = [];
        _searchTotal = 0;
        _searchNextOffset = null;
      }
    });
    if (query.isEmpty) return;
    _searchDebounce = Timer(const Duration(milliseconds: 250), () async {
      final timelineId = _selectedTimelineId;
      if (timelineId == null) {
        if (mounted && generation == _searchGeneration) {
          setState(() => _searchLoading = false);
        }
        return;
      }
      try {
        final result = await widget.api.searchCapsules(
          timelineId,
          query,
          offset: offset,
        );
        if (!mounted || generation != _searchGeneration) return;
        final items = (result['items'] as List? ?? const <dynamic>[])
            .whereType<Map>()
            .map(
              (item) => CapsuleItem.fromJson(Map<String, dynamic>.from(item)),
            )
            .toList();
        setState(() {
          _searchResults = append ? [..._searchResults, ...items] : items;
          _searchTotal = (result['total'] as num?)?.toInt() ?? items.length;
          _searchNextOffset = (result['nextOffset'] as num?)?.toInt();
          _searchLoading = false;
        });
      } catch (_) {
        if (!mounted || generation != _searchGeneration) return;
        final normalized = query.toLowerCase();
        final cached = _capsules
            .where(
              (item) =>
                  item.title.toLowerCase().contains(normalized) ||
                  item.body.toLowerCase().contains(normalized),
            )
            .skip(offset)
            .take(30)
            .toList();
        setState(() {
          _searchResults = append ? [..._searchResults, ...cached] : cached;
          _searchTotal = append ? _searchTotal : cached.length;
          _searchNextOffset = null;
          _searchLoading = false;
          _searchError = '离线搜索 · 仅显示此设备已缓存的记录';
        });
      }
    });
  }

  Widget _timelineView() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final current = _currentTimeline;
    final header = <Widget>[
      if (_error != null)
        Card(
          color: colors.tertiaryContainer,
          child: ListTile(
            iconColor: colors.onTertiaryContainer,
            textColor: colors.onTertiaryContainer,
            leading: const Icon(Icons.wifi_off_outlined),
            title: Text(_error!.startsWith('离线模式') ? '离线工作区' : '服务暂不可用'),
            subtitle: Text(
              [
                _error!,
                if (widget.offlineStore.pendingOperations.isNotEmpty)
                  '${widget.offlineStore.pendingOperations.length} 项待同步',
                if (_syncConflictCount > 0) '$_syncConflictCount 项需要处理版本冲突',
              ].join(' · '),
            ),
            trailing: IconButton(
              tooltip: '重试',
              onPressed: _reload,
              icon: const Icon(Icons.refresh),
            ),
          ),
        ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (current != null)
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 4),
                child: Text(current.name, style: theme.textTheme.titleLarge),
              ),
            if (current != null)
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  Text(
                    _timelineTimingLabel(current),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () => _shareTimeline(current),
                    style: TextButton.styleFrom(
                      foregroundColor: colors.onSurfaceVariant,
                      iconSize: 16,
                    ),
                    icon: const Icon(Icons.ios_share_outlined),
                    label: const Text('分享时间线'),
                  ),
                ],
              ),
          ],
        ),
      ),
    ];
    final status = <Widget>[
      if (_loading)
        const Padding(
          padding: EdgeInsets.all(36),
          child: Center(child: CircularProgressIndicator()),
        )
      else if (current == null)
        _EmptyState(title: '还没有时间线', detail: '从右上角的「时间线管理」创建第一条时间线。')
      else if (!_milestonesOnly &&
          _capsules.isEmpty &&
          _capsuleNextOffset == null)
        _EmptyState(
          title: '从第一条胶囊开始',
          detail: '记录一个日常片段，之后可以和时间线一起分享。',
          action: '新建胶囊',
          onPressed: _createCapsule,
        ),
    ];
    final itemCount = _loading || current == null ? 0 : _capsules.length;
    final showFooter =
        !_loading &&
        current != null &&
        (_capsuleNextOffset != null || _capsulePageError != null);
    return RefreshIndicator(
      onRefresh: _reload,
      child: CustomScrollView(
        key: PageStorageKey((current?.id, _milestonesOnly)),
        controller: _milestonesOnly ? _milestoneScroll : _timelineScroll,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            sliver: SliverList.list(children: header),
          ),
          if (current != null) PinnedHeaderSliver(child: _timelineFilter()),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 100),
            sliver: _loading || current == null
                ? SliverList.list(children: status)
                : _milestonesOnly
                ? _milestoneList(current.id)
                : SliverList.builder(
                    itemCount: status.length + itemCount + (showFooter ? 1 : 0),
                    itemBuilder: (_, index) {
                      if (index < status.length) return status[index];
                      final capsuleIndex = index - status.length;
                      if (capsuleIndex < itemCount) {
                        final item = _capsules[capsuleIndex];
                        return KeyedSubtree(
                          key: ValueKey(item.id),
                          child: _capsuleCard(item),
                        );
                      }
                      return _timelinePageFooter(
                        loading: _loadingMoreCapsules,
                        failed: _capsulePageError != null,
                        label: '胶囊',
                        onPressed: _loadMoreCapsules,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _timelineFilter() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final capsuleCount = _capsuleTotal ?? (_loading ? null : _capsules.length);
    final milestoneCount =
        _milestoneTotal ??
        (_loading ? null : _capsules.where((item) => item.milestone).length);
    return ColoredBox(
      color: theme.scaffoldBackgroundColor,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
        child: SegmentedButton<bool>(
          expandedInsets: EdgeInsets.zero,
          style: SegmentedButton.styleFrom(
            foregroundColor: colors.onSurfaceVariant,
            selectedForegroundColor: colors.onSurface,
            selectedBackgroundColor: colors.surfaceContainerHighest,
            side: BorderSide(color: colors.outlineVariant),
          ),
          segments: [
            ButtonSegment(
              value: false,
              label: Text(
                capsuleCount == null ? '全部胶囊' : '全部胶囊 $capsuleCount',
                textAlign: TextAlign.center,
              ),
            ),
            ButtonSegment(
              value: true,
              icon: const Icon(Icons.star_outline, size: 17),
              label: Text(
                milestoneCount == null ? '里程碑' : '里程碑 $milestoneCount',
                textAlign: TextAlign.center,
              ),
            ),
          ],
          showSelectedIcon: false,
          selected: {_milestonesOnly},
          onSelectionChanged: (selected) =>
              _setMilestoneFilter(selected.single),
        ),
      ),
    );
  }

  Widget _milestoneList(String timelineId) {
    final canShowItems = !_milestonePageFailed || _milestonesOffline;
    final items = canShowItems
        ? _visibleCapsules(
            timelineId,
            _milestones,
          ).where((item) => item.milestone).toList()
        : <CapsuleItem>[];
    final showFooter = _milestoneNextOffset != null || _milestonePageFailed;
    final colors = Theme.of(context).colorScheme;
    return SliverList.list(
      children: [
        if (_milestonesOffline)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 10),
            child: Text('离线 · 仅显示已缓存的里程碑'),
          ),
        if (items.isEmpty && !showFooter)
          _EmptyState(
            title: '还没有里程碑',
            detail: '在胶囊里标记里程碑后，它会出现在这里。',
            action: '查看全部胶囊',
            onPressed: () => _setMilestoneFilter(false),
          ),
        for (var index = 0; index < items.length; index++) ...[
          if (index == 0 ||
              _milestoneMonth(items[index - 1]) !=
                  _milestoneMonth(items[index]))
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 14, 4, 8),
              child: Semantics(
                header: true,
                child: Text(
                  _milestoneMonth(items[index]),
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(color: colors.onSurfaceVariant),
                ),
              ),
            ),
          TimelineMilestoneCard(
            key: ValueKey(items[index].id),
            item: items[index],
            api: widget.api,
            cacheScope: widget.offlineStore.mediaCacheScope,
            onTap: () => _openCapsuleDetail(items[index]),
          ),
        ],
        if (showFooter)
          _timelinePageFooter(
            loading: _loadingMilestones,
            failed: _milestonePageFailed,
            label: '里程碑',
            onPressed: _loadMoreMilestones,
          ),
      ],
    );
  }

  String _milestoneMonth(CapsuleItem item) {
    final date = item.eventDate;
    return date == null ? '日期未记录' : '${date.year}年${date.month}月';
  }

  Widget _timelinePageFooter({
    required bool loading,
    required bool failed,
    required String label,
    required VoidCallback onPressed,
  }) => Center(
    child: loading
        ? Padding(
            padding: const EdgeInsets.all(14),
            child: CircularProgressIndicator(
              strokeWidth: 2,
              constraints: const BoxConstraints.tightFor(width: 24, height: 24),
              semanticsLabel: '正在加载更多$label',
            ),
          )
        : TextButton(
            onPressed: onPressed,
            child: Text(failed ? '加载失败，点击重试' : '加载更多$label'),
          ),
  );

  Future<List<CapsuleItem>> _loadTrash(String timelineId) async {
    try {
      final items = await widget.api.trashedCapsules(timelineId);
      final cached = await _cachedTimelineCapsules(timelineId);
      final remoteIds = items.map((item) => item.id).toSet();
      final pendingDeletes = widget.offlineStore.pendingOperations
          .where(
            (operation) =>
                operation['timelineId'] == timelineId &&
                operation['kind'] == 'delete_capsule',
          )
          .map((operation) => operation['capsuleId'])
          .toSet();
      final confirmed = [
        ...items,
        ...cached.where(
          (item) =>
              pendingDeletes.contains(item.id) && !remoteIds.contains(item.id),
        ),
      ];
      await widget.offlineStore.saveCapsules(timelineId, [
        for (final item in cached)
          if (!item.deleted && !remoteIds.contains(item.id)) item.toJson(),
        for (final item in items) item.toJson(),
        for (final item in confirmed.skip(items.length))
          if (item.deleted) item.toJson(),
      ]);
      return _mergePending(
        timelineId,
        confirmed,
      ).where((item) => item.deleted).toList();
    } catch (error) {
      if (!_isNetworkUnavailable(error)) rethrow;
      final cached = await _cachedTimelineCapsules(timelineId);
      return _mergePending(
        timelineId,
        cached,
      ).where((item) => item.deleted).toList();
    }
  }

  Future<void> _showCapsuleTrash(Timeline timeline) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CapsuleTrashPage(
          api: widget.api,
          timelineName: timeline.name,
          cacheScope: widget.offlineStore.mediaCacheScope,
          dateLabel: _dateLabel,
          load: () => _loadTrash(timeline.id),
          canManage: (item) =>
              !timeline.archived &&
              (timeline.role == 'owner' ||
                  (timeline.role == 'editor' && item.authorId == _user['id'])),
          edit: (item) => item.syncConflict
              ? _resolveSyncConflict(item)
              : _editCapsule(item),
          restore: (item) async {
            await _setCapsuleDeleted(item, deleted: false);
          },
          purge: (item) async {
            await widget.api.applySyncOperation(
              widget.api.capsuleLifecycleOperation('purge_capsule', item),
            );
            final cached = await _cachedTimelineCapsules(item.timelineId);
            await widget.offlineStore.saveCapsules(item.timelineId, [
              for (final entry in cached)
                if (entry.id != item.id) entry.toJson(),
            ]);
            _editCapsuleDrafts.remove(item.id);
            _editCapsuleMedia.remove(item.id)?.dispose();
            await _reload();
          },
          describeError: _message,
        ),
      ),
    );
  }

  Future<void> _setCapsuleDeleted(
    CapsuleItem item, {
    required bool deleted,
  }) async {
    final operation = widget.api.capsuleLifecycleOperation(
      deleted ? 'delete_capsule' : 'restore_capsule',
      item,
    );
    try {
      await widget.api.applySyncOperation(operation);
      await _reload();
      _showInfo(deleted ? '已移入回收站' : '胶囊已恢复');
    } on ClaraApiException catch (error) {
      _showError(error);
    } catch (error) {
      if (!_isNetworkUnavailable(error)) {
        _showError(error);
        return;
      }
      await widget.offlineStore.queue(operation);
      final saved = CapsuleItem.fromJson({
        ...item.toJson(),
        'deleted': deleted,
        'pendingSync': true,
      });
      final cached = (await widget.offlineStore.capsules(item.timelineId))
          .map(CapsuleItem.fromJson)
          .where((entry) => entry.id != item.id)
          .toList();
      cached.add(saved);
      await widget.offlineStore.saveCapsules(
        item.timelineId,
        cached.map((entry) => entry.toJson()).toList(),
      );
      if (!mounted) return;
      setState(() {
        if (_currentTimeline?.id == item.timelineId) {
          final others = _capsules.where((entry) => entry.id != item.id);
          _capsules = [if (!deleted) saved, ...others];
        }
        _error = '离线模式 · 修改已保存在此设备，联网后自动同步';
      });
      _showInfo(deleted ? '已保存在此设备，联网后移入回收站' : '已保存在此设备，联网后恢复');
    }
  }

  Future<void> _confirmCapsuleDelete(CapsuleItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('移入回收站？'),
        content: const Text('胶囊和素材会保留，可稍后恢复。访客将无法查看这个胶囊，合集中的其他胶囊继续分享。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('移入回收站'),
          ),
        ],
      ),
    );
    if (confirmed == true) _setCapsuleDeleted(item, deleted: true);
  }

  Future<void> _resolveSyncConflict(CapsuleItem item) async {
    final operation = widget.offlineStore.pendingOperations
        .where(
          (entry) => entry['capsuleId'] == item.id && entry['conflict'] is Map,
        )
        .firstOrNull;
    if (operation == null) return;
    final conflict = Map<String, dynamic>.from(operation['conflict'] as Map);
    final current = conflict['current'] is Map
        ? Map<String, dynamic>.from(conflict['current'] as Map)
        : null;
    final choice = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (routeContext) => ClaraFormPage(
          title: '处理同步冲突',
          actionLabel: '本机版本另存为新胶囊',
          onSubmit: () => Navigator.pop(routeContext, 'copy'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '本机版本',
                        style: Theme.of(routeContext).textTheme.labelLarge,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        item.title,
                        style: Theme.of(routeContext).textTheme.titleMedium,
                      ),
                      if (item.body.isNotEmpty) Text(item.body),
                    ],
                  ),
                ),
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '服务器版本',
                        style: Theme.of(routeContext).textTheme.labelLarge,
                      ),
                      const SizedBox(height: 8),
                      if (current == null)
                        const Text('胶囊已删除或无权访问')
                      else ...[
                        Text(
                          '${current['title'] ?? '未命名胶囊'}',
                          style: Theme.of(routeContext).textTheme.titleMedium,
                        ),
                        if ((current['body'] ?? '').toString().isNotEmpty)
                          Text('${current['body']}'),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: () => Navigator.pop(routeContext, 'server'),
                child: const Text('采用服务器版本'),
              ),
              if (current != null)
                OutlinedButton(
                  onPressed: () => Navigator.pop(routeContext, 'merge'),
                  child: const Text('合并不同字段'),
                ),
            ],
          ),
        ),
      ),
    );
    if (choice == null) return;
    if (choice == 'merge' && current != null) {
      await _mergeConflictOperation(operation, current, conflict);
      return;
    }
    await widget.offlineStore.complete('${operation['operationId']}');
    if (choice == 'copy') {
      await widget.offlineStore.queue(
        widget.api.createCapsuleOperation(
          timelineId: item.timelineId,
          title: item.title,
          body: item.body,
          eventDate: item.eventDate ?? DateTime.now(),
          milestone: item.milestone,
          location: item.location,
          mediaIds: item.mediaIds,
        ),
      );
    }
    await _reload();
  }

  Future<void> _mergeConflictOperation(
    Map<String, dynamic> operation,
    Map<String, dynamic> current,
    Map<String, dynamic> conflict,
  ) async {
    final base = operation['baseCapsule'] is Map
        ? Map<String, dynamic>.from(operation['baseCapsule'] as Map)
        : <String, dynamic>{};
    final local = Map<String, dynamic>.from(operation['capsule'] as Map);
    String? mergeField(String key) => mergeThreeWayText(
      '${base[key] ?? ''}',
      '${local[key] ?? ''}',
      '${current[key] ?? ''}',
    );
    var title = mergeField('title');
    var body = mergeField('body');
    if (title == null || body == null) {
      final mergedText = await Navigator.of(context)
          .push<({String title, String body})>(
            MaterialPageRoute(
              builder: (_) => CapsuleConflictMergePage(
                initialTitle: title ?? '${local['title'] ?? ''}',
                initialBody: body ?? '${local['body'] ?? ''}',
                serverTitle: '${current['title'] ?? '未命名胶囊'}',
                serverBody: '${current['body'] ?? ''}',
              ),
            ),
          );
      if (!mounted || mergedText == null) return;
      title = mergedText.title;
      body = mergedText.body;
    }
    dynamic pickField(String key) {
      if (local[key] == base[key]) return current[key];
      if (current[key] == base[key] || local[key] == current[key]) {
        return local[key];
      }
      return current[key];
    }

    final baseMedia = (base['mediaIds'] as List? ?? const [])
        .map((v) => '$v')
        .toList();
    final localMedia = (local['mediaIds'] as List? ?? const [])
        .map((v) => '$v')
        .toList();
    final remoteMedia = (current['mediaIds'] as List? ?? const [])
        .map((v) => '$v')
        .toList();
    final rawMedia =
        mergeThreeWayMediaIds(baseMedia, localMedia, remoteMedia) ??
        remoteMedia;
    final baseLocation = CapsuleLocation.fromJson(base['location']);
    final remoteLocation = CapsuleLocation.fromJson(current['location']);
    final localLocation = local.containsKey('location')
        ? CapsuleLocation.fromJson(local['location'])
        : baseLocation;
    final mergedLocation =
        localLocation != baseLocation && remoteLocation == baseLocation
        ? localLocation
        : remoteLocation;
    final merged = widget.api.saveCapsuleOperation(
      timelineId: '${operation['timelineId']}',
      capsuleId: '${operation['capsuleId']}',
      baseVersion:
          (conflict['currentVersion'] as num?)?.toInt() ??
          (current['version'] as num?)?.toInt() ??
          0,
      title: title,
      body: body,
      eventDate:
          DateTime.tryParse('${pickField('eventDate')}') ?? DateTime.now(),
      milestone: pickField('milestone') == true,
      visibility:
          '${pickField('visibility') ?? current['visibility'] ?? 'timeline'}',
      mediaIds: rawMedia,
      location: mergedLocation,
      clearLocation: remoteLocation != null && mergedLocation == null,
    );
    if (operation['kind'] == 'edit_deleted_capsule' &&
        current['deleted'] == true) {
      merged['kind'] = 'edit_deleted_capsule';
    }
    merged['baseCapsule'] = current;
    if (operation['shareCollectionId'] case final String id) {
      merged['shareCollectionId'] = id;
    }
    await widget.offlineStore.complete('${operation['operationId']}');
    try {
      await widget.api.applySyncOperation(merged);
      await _shareSavedCapsule(merged);
    } on ClaraApiException catch (error) {
      await widget.offlineStore.queue(merged);
      if (error.statusCode == HttpStatus.conflict) {
        await widget.offlineStore.markConflict(
          '${merged['operationId']}',
          error.data,
        );
      }
    } catch (error) {
      if (_isNetworkUnavailable(error)) {
        await widget.offlineStore.queue(merged);
      } else {
        rethrow;
      }
    }
    await _reload();
  }

  Future<void> _editCapsule(CapsuleItem item) async {
    if (!_openCapsuleEditors.add(item.id)) return;
    try {
      await _showEditCapsule(item);
    } finally {
      _openCapsuleEditors.remove(item.id);
    }
  }

  Future<void> _showEditCapsule(CapsuleItem item) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final draft = _editCapsuleDrafts[item.id];
    final draftMedia = _editCapsuleMedia.putIfAbsent(
      item.id,
      () => CapsuleDraftMedia(
        widget.api,
        widget.offlineStore,
        existing: item.mediaIds,
      ),
    );
    final timeline = _timelines
        .where((timeline) => timeline.id == item.timelineId)
        .firstOrNull;
    late TextEditingController title;
    late TextEditingController body;
    var eventDate =
        draft?['eventDate'] as DateTime? ?? item.eventDate ?? DateTime.now();
    var milestone = draft?['milestone'] as bool? ?? item.milestone;
    var location = draft?.containsKey('location') == true
        ? draft!['location'] as CapsuleLocation?
        : item.location;

    final shareable = !item.deleted && item.visibility != 'private';
    var share = shareable ? (draft?['share'] as ShareCollection?) : null;
    final copy = _CapsuleCopyDraft();

    final changes = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) => _CapsuleDraftSheet(
        initialTitle: draft?['title'] as String? ?? item.title,
        initialBody: draft?['body'] as String? ?? item.body,
        builder: (context, draftTitle, draftBody, titleFocus, bodyFocus) {
          title = draftTitle;
          body = draftBody;
          return Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
            ),
            child: StatefulBuilder(
              builder: (context, setDialogState) => Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: SizedBox(
                    height: MediaQuery.sizeOf(context).height * .88,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '编辑胶囊',
                                  style: Theme.of(context).textTheme.titleLarge,
                                ),
                              ),
                              IconButton(
                                tooltip: '关闭编辑面板',
                                onPressed: () => Navigator.pop(sheetContext),
                                icon: const Icon(Icons.close),
                              ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.symmetric(horizontal: 20),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _accessibleTextField(
                                  label: '标题',
                                  controller: title,
                                  focusNode: titleFocus,
                                  maxLength: 100,
                                ),
                                const SizedBox(height: 10),
                                _accessibleTextField(
                                  label: '写下这一刻',
                                  controller: body,
                                  focusNode: bodyFocus,
                                  maxLength: 3000,
                                  maxLines: 5,
                                ),
                                _aiCopyControls(
                                  context,
                                  copy,
                                  draftMedia,
                                  title,
                                  body,
                                  setDialogState,
                                ),
                                ListTile(
                                  contentPadding: EdgeInsets.zero,
                                  leading: const Icon(Icons.event_outlined),
                                  title: const Text('发生日期'),
                                  subtitle: Text(_dateLabel(eventDate)),
                                  onTap: () async {
                                    final selected = await _pickCapsuleDate(
                                      sheetContext,
                                      eventDate,
                                    );
                                    if (selected != null) {
                                      setDialogState(
                                        () => eventDate = selected,
                                      );
                                    }
                                  },
                                ),
                                CheckboxListTile(
                                  contentPadding: EdgeInsets.zero,
                                  value: milestone,
                                  title: const Text('标记为里程碑'),
                                  secondary: const Icon(
                                    Icons.star_outline,
                                    color: Colors.amber,
                                  ),
                                  onChanged: (value) => setDialogState(
                                    () => milestone = value ?? false,
                                  ),
                                ),
                                _draftMediaPicker(
                                  timeline,
                                  draftMedia,
                                  eventDate,
                                  copy: copy,
                                  updateCopy: setDialogState,
                                ),
                                _locationField(
                                  context,
                                  timelineId: item.timelineId,
                                  location: location,
                                  onChanged: (value) =>
                                      setDialogState(() => location = value),
                                ),
                                if (shareable)
                                  CapsuleShareDestinationField(
                                    api: widget.api,
                                    capsuleId: item.id,
                                    selected: share,
                                    onChanged: (value) =>
                                        setDialogState(() => share = value),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                          child: copy.selecting
                              ? _capsuleCopyFooter(
                                  context,
                                  copy,
                                  draftMedia,
                                  title,
                                  body,
                                  setDialogState,
                                )
                              : ListenableBuilder(
                                  listenable: draftMedia,
                                  builder: (context, _) =>
                                      ValueListenableBuilder<TextEditingValue>(
                                        valueListenable: title,
                                        builder: (context, value, _) =>
                                            FilledButton(
                                              onPressed:
                                                  copy.generating ||
                                                      !draftMedia.canSave ||
                                                      value.text.trim().isEmpty
                                                  ? null
                                                  : () => Navigator.pop(
                                                      sheetContext,
                                                      {
                                                        'title': value.text
                                                            .trim(),
                                                        'body': body.text
                                                            .trim(),
                                                        'eventDate': eventDate,
                                                        'milestone': milestone,
                                                        'location': location,
                                                        'mediaIds':
                                                            draftMedia.mediaIds,
                                                      },
                                                    ),
                                              child: const Text('保存'),
                                            ),
                                      ),
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
    if (!mounted) return;
    if (changes == null) {
      _editCapsuleDrafts[item.id] = {
        'title': title.text,
        'body': body.text,
        'eventDate': eventDate,
        'milestone': milestone,
        'location': location,
        'share': share,
      };
    } else {
      _editCapsuleDrafts.remove(item.id);
    }
    if (changes == null) return;
    final edited = CapsuleItem(
      id: item.id,
      timelineId: item.timelineId,
      title: changes['title'] as String,
      body: changes['body'] as String,
      eventDate: changes['eventDate'] as DateTime,
      milestone: changes['milestone'] as bool,
      location: changes['location'] as CapsuleLocation?,
      createdAt: item.createdAt,
      likes: item.likes,
      likedByMe: item.likedByMe,
      comments: item.comments,
      authorId: item.authorId,
      mediaIds: List<String>.from(changes['mediaIds'] as List),
      version: item.version,
      pendingSync: true,
      deleted: item.deleted,
      visibility: item.visibility,
    );
    final operation = widget.api.saveCapsuleOperation(
      timelineId: item.timelineId,
      capsuleId: item.id,
      baseVersion: item.version,
      title: edited.title,
      body: edited.body,
      eventDate: edited.eventDate!,
      milestone: edited.milestone,
      location: edited.location,
      clearLocation: item.location != null && edited.location == null,
      visibility: edited.visibility,
      mediaIds: edited.mediaIds,
    );
    operation['localMediaIds'] = draftMedia.localMediaIds;
    if (share != null) operation['shareCollectionId'] = share!.id;
    if (item.deleted) operation['kind'] = 'edit_deleted_capsule';
    operation['baseCapsule'] = item.toJson();
    await widget.offlineStore.queue(operation);
    try {
      final prepared = await _prepareLocalMedia(operation);
      await widget.api.applySyncOperation(prepared);
      await _shareSavedCapsule(prepared);
      await widget.offlineStore.complete('${operation['operationId']}');
      _finishMediaEdit(item.id, draftMedia);
      await _reload();
    } on ClaraApiException catch (error) {
      if (error.statusCode != HttpStatus.conflict) {
        await widget.offlineStore.complete('${operation['operationId']}');
        _editCapsuleDrafts[item.id] = {
          'title': edited.title,
          'body': edited.body,
          'eventDate': edited.eventDate,
          'milestone': edited.milestone,
          'location': edited.location,
          'share': share,
        };
        _showError(error);
        return;
      }
      _finishMediaEdit(item.id, draftMedia);
      await widget.offlineStore.markConflict(
        '${operation['operationId']}',
        error.data,
      );
      await _keepEditedCapsuleLocally(item.timelineId, edited, true);
    } catch (error) {
      if (!_isNetworkUnavailable(error)) {
        await widget.offlineStore.complete('${operation['operationId']}');
        _editCapsuleDrafts[item.id] = {
          'title': edited.title,
          'body': edited.body,
          'eventDate': edited.eventDate,
          'milestone': edited.milestone,
          'location': edited.location,
          'share': share,
        };
        _showError(error);
        return;
      }
      _finishMediaEdit(item.id, draftMedia);
      await _keepEditedCapsuleLocally(item.timelineId, edited, false);
    }
  }

  void _finishMediaEdit(String capsuleId, CapsuleDraftMedia media) {
    if (!mounted) return;
    _editCapsuleMedia.remove(capsuleId);
    media.clearAfterSave();
    media.dispose();
  }

  Future<void> _keepEditedCapsuleLocally(
    String timelineId,
    CapsuleItem edited,
    bool conflict,
  ) async {
    final saved = CapsuleItem.fromJson({
      ...edited.toJson(),
      'pendingSync': true,
      'syncConflict': conflict,
    });
    final updated = [
      if (!saved.deleted) saved,
      ..._capsules.where((item) => item.id != saved.id),
    ];
    await _cacheCapsules(timelineId, [saved]);
    if (!mounted) return;
    setState(() {
      if (_currentTimeline?.id == timelineId) _capsules = updated;
      _syncConflictCount = conflict
          ? _syncConflictCount + 1
          : _syncConflictCount;
      _error = conflict ? '在线 · 需要处理版本冲突' : '离线模式 · 修改已保存在此设备，联网后自动同步';
    });
  }

  Future<void> _refreshCapsuleEngagement(
    String id,
    ValueChanged<CapsuleItem>? onUpdated,
  ) async {
    final request = Object();
    _engagementRefreshes[id] = request;
    try {
      final fresh = await widget.api.capsule(id);
      if (!mounted || _engagementRefreshes[id] != request) return;
      _replaceEngagement(fresh);
      onUpdated?.call(fresh);
    } catch (error) {
      if (_engagementRefreshes[id] == request) _showError(error);
    } finally {
      if (_engagementRefreshes[id] == request) _engagementRefreshes.remove(id);
    }
  }

  void _replaceEngagement(CapsuleItem fresh) {
    CapsuleItem update(CapsuleItem item) => item.id == fresh.id
        ? _withCapsuleCounts(
            item,
            likes: fresh.likes,
            comments: fresh.comments,
            likedByMe: fresh.likedByMe,
          )
        : item;
    setState(() {
      _capsules = _capsules.map(update).toList();
      _searchResults = _searchResults.map(update).toList();
    });
  }

  Future<void> _likeCapsule(
    CapsuleItem item,
    ValueChanged<CapsuleItem>? onUpdated,
  ) async {
    if (!_likingCapsules.add(item.id)) return;
    final liked = !item.likedByMe;
    final preview = _withCapsuleCounts(
      item,
      likes: (item.likes + (liked ? 1 : -1)).clamp(0, item.likes + 1),
      likedByMe: liked,
    );
    _replaceEngagement(preview);
    onUpdated?.call(preview);
    try {
      await widget.api.setLike(item.id, liked);
      if (mounted) await _refreshCapsuleEngagement(item.id, onUpdated);
    } catch (error) {
      if (mounted) {
        final latest =
            _capsules.where((entry) => entry.id == item.id).firstOrNull ??
            _searchResults.where((entry) => entry.id == item.id).firstOrNull ??
            item;
        final restored = _withCapsuleCounts(
          latest,
          likes: item.likes,
          likedByMe: item.likedByMe,
        );
        _replaceEngagement(restored);
        onUpdated?.call(restored);
        _showError(error);
      }
    } finally {
      _likingCapsules.remove(item.id);
    }
  }

  Widget _likeButton(
    CapsuleItem capsule, {
    ValueChanged<CapsuleItem>? onUpdated,
    bool compact = false,
  }) {
    final liked = capsule.likedByMe;
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: liked ? '取消赞' : '点赞',
      child: TextButton.icon(
        style: compact
            ? TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              )
            : null,
        onPressed: () => _likeCapsule(capsule, onUpdated),
        icon: Icon(
          liked ? Icons.favorite : Icons.favorite_border,
          size: 20,
          color: liked ? colors.error : null,
        ),
        label: Text(
          '${capsule.likes}',
          semanticsLabel: '${liked ? '取消赞' : '点赞'}，${capsule.likes} 个赞',
        ),
      ),
    );
  }

  Future<void> _openCapsuleDetail(
    CapsuleItem item, {
    bool showComments = false,
    Map<String, dynamic>? replyTo,
  }) async {
    final current = ValueNotifier(item);
    final shareRevision = ValueNotifier(0);
    final commentsAnchor = GlobalKey();
    final comments = GlobalKey<CapsuleCommentsState>();
    final role = _timelines
        .where((timeline) => timeline.id == item.timelineId)
        .firstOrNull
        ?.role;
    final canEdit =
        role == 'owner' ||
        (role == 'editor' && item.authorId == widget.user['id']);
    var routeOpen = true;

    void updateEngagement(CapsuleItem fresh) {
      if (!routeOpen) return;
      current.value = _withCapsuleCounts(
        current.value,
        likes: fresh.likes,
        comments: fresh.comments,
        likedByMe: fresh.likedByMe,
      );
    }

    void scrollToComments() {
      final anchor = commentsAnchor.currentContext;
      if (anchor != null) {
        unawaited(
          Scrollable.ensureVisible(
            anchor,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
          ),
        );
      }
    }

    var scrollOnOpen = showComments;
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (context) {
            if (scrollOnOpen) {
              scrollOnOpen = false;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!routeOpen) return;
                scrollToComments();
                final state = comments.currentState;
                if (state != null && replyTo != null) {
                  unawaited(state.composeReply(replyTo));
                }
              });
            }
            return Scaffold(
              appBar: AppBar(
                title: const Text('胶囊详情'),
                actions: [
                  if (canEdit)
                    IconButton(
                      tooltip: '编辑胶囊',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () async {
                        await _editCapsule(current.value);
                        if (!routeOpen || !mounted) return;
                        final saved = _capsules
                            .where((entry) => entry.id == item.id)
                            .firstOrNull;
                        if (saved != null) current.value = saved;
                        shareRevision.value++;
                      },
                    ),
                  IconButton(
                    tooltip: '分享',
                    icon: const Icon(Icons.ios_share_outlined),
                    onPressed: () async {
                      await _shareCapsule(selected: current.value);
                      if (routeOpen) shareRevision.value++;
                    },
                  ),
                ],
              ),
              bottomNavigationBar: ValueListenableBuilder<CapsuleItem>(
                valueListenable: current,
                builder: (context, capsule, _) => Material(
                  color: Theme.of(context).colorScheme.surfaceContainer,
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 4,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: FilledButton.tonalIcon(
                              onPressed: () => comments.currentState?.compose(),
                              icon: const Icon(Icons.edit_outlined, size: 18),
                              label: const Text(
                                '写评论',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          _likeButton(capsule, onUpdated: updateEngagement),
                          TextButton.icon(
                            onPressed: scrollToComments,
                            icon: const Icon(
                              Icons.mode_comment_outlined,
                              size: 20,
                            ),
                            label: Text(
                              '${capsule.comments}',
                              semanticsLabel: '查看评论，${capsule.comments} 条评论',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              body: CustomScrollView(
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                    sliver: SliverToBoxAdapter(
                      child: ValueListenableBuilder<CapsuleItem>(
                        valueListenable: current,
                        builder: (context, capsule, _) => _capsuleCard(
                          capsule,
                          isDetail: true,
                          shareRevision: shareRevision,
                        ),
                      ),
                    ),
                  ),
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                    sliver: CapsuleComments(
                      key: comments,
                      api: widget.api,
                      capsuleId: item.id,
                      anchor: commentsAnchor,
                      capsule: current,
                      currentUser: _user,
                      membersLoader: item.visibility == 'private'
                          ? null
                          : () => widget.api.capsuleMentionMembers(item.id),
                      onPosted: () {
                        if (mounted) {
                          unawaited(
                            _refreshCapsuleEngagement(
                              item.id,
                              updateEngagement,
                            ),
                          );
                        }
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      );
    } finally {
      routeOpen = false;
      current.dispose();
      shareRevision.dispose();
    }
  }

  Widget _capsuleCard(
    CapsuleItem item, {
    bool isDetail = false,
    Listenable? shareRevision,
  }) {
    final theme = Theme.of(context);
    final timeline = _timelines
        .where((entry) => entry.id == item.timelineId)
        .firstOrNull;
    final elapsed = _capsuleElapsed(timeline?.countingStart, item.eventDate);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: isDetail ? null : () => _openCapsuleDetail(item),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 9,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (elapsed != null)
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: theme.colorScheme.primaryContainer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              child: Text(
                                elapsed,
                                semanticsLabel: '距时间线起点 $elapsed',
                                style: theme.textTheme.labelLarge?.copyWith(
                                  color: theme.colorScheme.onPrimaryContainer,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        Text(
                          _dateLabel(item.eventDate),
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (item.pendingSync)
                    Padding(
                      padding: EdgeInsets.only(right: 6),
                      child: Text(
                        item.syncConflict ? '需要处理冲突' : '本机待同步',
                        style: TextStyle(
                          color: Colors.deepOrange,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  if (item.milestone)
                    const Icon(Icons.star, color: Colors.amber, size: 20),
                  if (!isDetail)
                    PopupMenuButton<String>(
                      tooltip: '更多操作',
                      onSelected: (value) {
                        if (value == 'edit') _editCapsule(item);
                        if (value == 'delete') _confirmCapsuleDelete(item);
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'edit', child: Text('编辑胶囊')),
                        PopupMenuItem(value: 'delete', child: Text('移入回收站')),
                      ],
                    ),
                ],
              ),
              Text(
                item.title,
                style: isDetail
                    ? theme.textTheme.headlineSmall
                    : theme.textTheme.titleMedium,
              ),
              if (item.body.isNotEmpty) ...[
                const SizedBox(height: 7),
                Text(
                  item.body,
                  maxLines: isDetail ? null : 4,
                  overflow: isDetail ? null : TextOverflow.ellipsis,
                ),
              ],
              if (item.syncConflict)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: () => _resolveSyncConflict(item),
                    icon: const Icon(Icons.merge_type_outlined),
                    label: const Text('处理同步冲突'),
                  ),
                ),
              if (item.mediaIds.isNotEmpty) ...[
                const SizedBox(height: 10),
                if (isDetail && shareRevision != null)
                  CapsuleSharedMediaGallery(
                    api: widget.api,
                    capsule: item,
                    cacheScope: widget.offlineStore.mediaCacheScope,
                    refresh: shareRevision,
                    openCollection: (id) => Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => ShareDetailPage(
                          api: widget.api,
                          collectionId: id,
                          cacheScope: widget.offlineStore.mediaCacheScope,
                        ),
                      ),
                    ),
                  )
                else
                  CapsuleGallery(
                    api: widget.api,
                    mediaIds: item.mediaIds,
                    grid: isDetail,
                    cacheScope: widget.offlineStore.mediaCacheScope,
                  ),
              ],
              if (item.location case final location?)
                Padding(
                  padding: EdgeInsets.only(
                    top: item.mediaIds.isEmpty ? 8 : 12,
                    right: 4,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Icon(
                          Icons.place_outlined,
                          size: 15,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          location.displayName,
                          maxLines: isDetail ? null : 1,
                          overflow: isDetail ? null : TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (!isDetail) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    _likeButton(item, compact: true),
                    IconButton(
                      tooltip: '评论',
                      visualDensity: VisualDensity.compact,
                      onPressed: () =>
                          _openCapsuleDetail(item, showComments: true),
                      icon: const Icon(Icons.mode_comment_outlined, size: 19),
                    ),
                    Text(
                      '${item.comments}',
                      semanticsLabel: '${item.comments} 条评论',
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: () => _shareCapsule(selected: item),
                      icon: const Icon(Icons.ios_share_outlined, size: 18),
                      label: const Text('分享'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openNotification(
    Map<String, dynamic> message, {
    bool reply = false,
  }) async {
    if (_openingNotification) return;
    _openingNotification = true;
    try {
      final id = message['id'];
      if (message['read'] != true && id is String && id.isNotEmpty) {
        unawaited(_markNotificationsRead(id));
      }
      final entityId = message['entityId'];
      if (message['entityType'] == 'capsule' &&
          entityId is String &&
          entityId.isNotEmpty) {
        final capsule = await widget.api.capsule(entityId);
        if (!mounted || _tab != 3) return;
        if (capsule.deleted) {
          _showInfo('胶囊已移到回收站。', isError: true);
          return;
        }
        await _openCapsuleDetail(
          capsule,
          replyTo: reply
              ? {'id': message['commentId'], 'userName': message['actorName']}
              : null,
          showComments: switch (message['kind']) {
            'comment' || 'comment_reply' || 'comment_mention' => true,
            _ => false,
          },
        );
        return;
      }
      final timeline = _timelines
          .where((item) => item.id == message['timelineId'])
          .firstOrNull;
      if (timeline != null) {
        setState(() => _tab = 0);
        await _selectTimeline(timeline.id);
      } else {
        _showInfo('这条消息没有可打开的胶囊。');
      }
    } on ClaraApiException catch (error) {
      if (!mounted || _tab != 3) return;
      if (error.statusCode == HttpStatus.notFound ||
          error.statusCode == HttpStatus.forbidden ||
          error.statusCode == HttpStatus.gone) {
        _showInfo('胶囊已删除或当前账号无法访问。', isError: true);
      } else {
        _showError(error);
      }
    } catch (error) {
      if (mounted && _tab == 3) _showError(error);
    } finally {
      _openingNotification = false;
    }
  }

  Future<void> _toggleNotificationCommentLike(
    Map<String, dynamic> message,
  ) async {
    final id = message['id'] as String;
    if (!_updatingCommentLikes.add(id)) return;
    setState(() {});
    final liked = message['commentLikedByMe'] != true;
    try {
      await widget.api.setNotificationCommentLike(id, liked);
      if (!mounted) return;
      _notificationRequest++;
      setState(() {
        _notifications = [
          for (final item in _notifications)
            if (item['id'] == id)
              {...item, 'commentLikedByMe': liked}
            else
              item,
        ];
      });
    } catch (error) {
      if (mounted) _showError(error);
    } finally {
      _updatingCommentLikes.remove(id);
      if (mounted) setState(() {});
    }
  }

  Widget _notificationView() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    return RefreshIndicator(
      onRefresh: _refreshNotifications,
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        itemCount: _notifications.isEmpty ? 2 : _notifications.length + 1,
        separatorBuilder: (context, index) => const Divider(height: 1),
        itemBuilder: (context, index) {
          if (index == 0) {
            return Row(
              children: [
                Expanded(
                  child: Text(
                    '互动消息',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                TextButton.icon(
                  onPressed: _notifications.any((item) => item['read'] != true)
                      ? () async {
                          await _markNotificationsRead();
                        }
                      : null,
                  icon: const Icon(Icons.done_all, size: 18),
                  label: const Text('全部已读'),
                ),
              ],
            );
          }
          if (_notifications.isEmpty) {
            return const Padding(
              padding: EdgeInsets.only(top: 48),
              child: _EmptyState(
                title: '还没有新消息',
                detail: '有人发布胶囊、评论或点赞时，会在这里通知你。',
              ),
            );
          }
          final message = _notifications[index - 1];
          final commentId = message['commentId'];
          final canInteract = commentId is String && commentId.isNotEmpty;
          return NotificationRow(
            key: ValueKey(message['id']),
            api: widget.api,
            cacheScope: widget.offlineStore.mediaCacheScope,
            message: message,
            time: _relativeTime(message['createdAt']),
            onOpen: () => _openNotification(message),
            onReply: canInteract
                ? () => _openNotification(message, reply: true)
                : null,
            onLike:
                canInteract && !_updatingCommentLikes.contains(message['id'])
                ? () => _toggleNotificationCommentLike(message)
                : null,
          );
        },
      ),
    );
  }

  Widget _profileView() => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      Card(
        child: ListTile(
          leading: AccountAvatar(api: widget.api, user: _user),
          title: Text(_user['name']?.toString() ?? 'Clara 用户'),
          subtitle: Text(_user['login']?.toString() ?? ''),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => AccountProfilePage(
                api: widget.api,
                user: _user,
                onChanged: (user) async {
                  if (!mounted) return;
                  setState(() => _user = user);
                  final token = widget.api.token;
                  if (token != null) {
                    await OfflineStore.rememberProfile(
                      widget.api.baseUrl,
                      token,
                      user,
                    );
                  }
                },
              ),
            ),
          ),
        ),
      ),
      const SizedBox(height: 10),
      Card(
        child: Column(
          children: [
            const _AppearanceSetting(),
            const Divider(height: 1, indent: 56),
            ListTile(
              leading: const Icon(Icons.link_outlined),
              title: const Text('分享管理'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _manageShares,
            ),
            const Divider(height: 1, indent: 56),
            ListTile(
              leading: const Icon(Icons.settings_outlined),
              title: const Text('实例设置'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _settings,
            ),
            const Divider(height: 1, indent: 56),
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('关于清来'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push<void>(
                MaterialPageRoute(builder: (_) => const AboutClaraPage()),
              ),
            ),
            const Divider(height: 1, indent: 56),
            ListTile(
              leading: const Icon(Icons.switch_account_outlined),
              title: const Text('切换账号'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _loggingOut
                  ? null
                  : () => _openAccountSwitcher(
                      context,
                      server: widget.api.baseUrl,
                      current: _user,
                      currentApi: widget.api,
                    ),
            ),
            const Divider(height: 1, indent: 56),
            ListTile(
              leading: const Icon(Icons.logout),
              title: const Text('退出登录'),
              onTap: _loggingOut ? null : _confirmLogout,
            ),
          ],
        ),
      ),
    ],
  );

  Future<void> _confirmLogout() async {
    if (_loggingOut) return;
    setState(() => _loggingOut = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('退出登录？'),
          content: const Text('退出后，重新访问此账号需要再次登录。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.errorContainer,
                foregroundColor: Theme.of(context).colorScheme.onErrorContainer,
              ),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认退出'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      try {
        await widget.api.logout();
      } catch (error) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('无法撤销服务端会话：${_message(error)}')),
          );
        }
        return;
      }
      await OfflineStore.clearSession();
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const LoginPage()),
        (_) => false,
      );
    } finally {
      if (mounted) setState(() => _loggingOut = false);
    }
  }

  Future<void> _manageShares() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ShareCollectionsPage(
          api: widget.api,
          cacheScope: widget.offlineStore.mediaCacheScope,
        ),
      ),
    );
  }

  Future<void> _settings({InstanceSettingSection? initialSection}) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => InstanceSettingsPage(
          api: widget.api,
          initialSection: initialSection,
        ),
      ),
    );
  }
}

class _ClaraNavItem extends StatelessWidget {
  const _ClaraNavItem({
    required this.label,
    required this.icon,
    required this.selectedIcon,
    required this.selected,
    required this.onPressed,
    this.badge = 0,
  });

  final String label;
  final IconData icon;
  final IconData selectedIcon;
  final bool selected;
  final int badge;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        child: Tooltip(
          message: label,
          child: InkWell(
            onTap: onPressed,
            borderRadius: BorderRadius.circular(16),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Icon(
                        selected ? selectedIcon : icon,
                        color: selected
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                      if (badge > 0)
                        Positioned(
                          right: -9,
                          top: -6,
                          child: Container(
                            constraints: const BoxConstraints(
                              minWidth: 16,
                              minHeight: 16,
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            decoration: BoxDecoration(
                              color: colors.error,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            alignment: Alignment.center,
                            child: Text(
                              badge > 99 ? '99+' : '$badge',
                              style: TextStyle(
                                color: colors.onError,
                                fontSize: 9,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    label,
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: selected
                          ? colors.primary
                          : colors.onSurfaceVariant,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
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

class _CapsuleCopyDraft {
  final mediaKey = GlobalKey();
  final previewKey = GlobalKey();
  final selected = <String>{};
  bool selecting = false;
  bool generating = false;
  String? preview;
  List<String> lastMedia = const [];
}

class _CapsuleDraftPreviewAsset extends GalleryAsset {
  _CapsuleDraftPreviewAsset(this.item)
    : super(
        id: item.key,
        name: item.name,
        kind: item.isVideo ? 'video' : 'image',
      );

  final DraftMediaItem item;
}

class ClaraMediaGrid extends StatelessWidget {
  const ClaraMediaGrid({
    super.key,
    required this.keys,
    required this.api,
    required this.onReorder,
    required this.onRemove,
    this.media = const {},
    this.cacheScope,
    this.onPreview,
    this.onRetry,
    this.selectedForCopy,
    this.onCopyToggle,
  });

  final List<String> keys;
  final Map<String, DraftMediaItem> media;
  final ClaraApi api;
  final String? cacheScope;
  final ValueChanged<String>? onPreview;
  final void Function(int from, int to) onReorder;
  final void Function(String key) onRemove;
  final void Function(DraftMediaItem)? onRetry;
  final Set<String>? selectedForCopy;
  final ValueChanged<String>? onCopyToggle;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final tileSize = (constraints.maxWidth - 14) / 3;
      return GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: keys.length,
        findChildIndexCallback: (key) {
          final index = keys.indexOf((key as ValueKey<String>).value);
          return index < 0 ? null : index;
        },
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: 7,
          mainAxisSpacing: 7,
        ),
        itemBuilder: (context, index) {
          final id = keys[index];
          final item = media[id];
          final name = _shortMediaName(item?.name ?? id);
          final remoteId = item == null
              ? id
              : item.status == DraftMediaStatus.ready
              ? item.mediaId
              : null;
          Widget tile() => _DraftMediaTile(
            name: name,
            item: item,
            mediaId: remoteId,
            api: api,
            cacheScope: cacheScope,
          );
          final selected = selectedForCopy;
          if (selected != null) {
            final checked = selected.contains(remoteId);
            final enabled =
                onCopyToggle != null &&
                remoteId != null &&
                (checked || selected.length < 4);
            final colors = Theme.of(context).colorScheme;
            return Semantics(
              key: ValueKey(id),
              label: '参考素材 ${index + 1}，$name',
              selected: checked,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  tile(),
                  Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: enabled
                          ? () => onCopyToggle?.call(remoteId)
                          : null,
                      child: Container(
                        alignment: Alignment.topRight,
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          border: checked
                              ? Border.all(color: colors.primary, width: 2)
                              : null,
                        ),
                        child: CircleAvatar(
                          radius: 12,
                          backgroundColor: checked
                              ? colors.primary
                              : colors.surface,
                          foregroundColor: checked
                              ? colors.onPrimary
                              : colors.onSurfaceVariant,
                          child: Icon(
                            checked
                                ? Icons.check
                                : Icons.radio_button_unchecked,
                            size: 16,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          }
          return DragTarget<String>(
            key: ValueKey(id),
            onWillAcceptWithDetails: (details) =>
                details.data != id && keys.contains(details.data),
            onAcceptWithDetails: (details) {
              final from = keys.indexOf(details.data);
              if (from >= 0 && from != index) onReorder(from, index);
            },
            builder: (context, candidates, rejected) => Semantics(
              label: '${index == 0 ? '封面，' : ''}素材 ${index + 1}，$name',
              customSemanticsActions: {
                CustomSemanticsAction(label: '预览素材'): () => onPreview?.call(id),
                if (index > 0)
                  CustomSemanticsAction(label: '向前移动素材'): () =>
                      onReorder(index, index - 1),
                if (index < keys.length - 1)
                  CustomSemanticsAction(label: '向后移动素材'): () =>
                      onReorder(index, index + 1),
                CustomSemanticsAction(label: '移除素材'): () => onRemove(id),
              },
              child: LongPressDraggable<String>(
                data: id,
                feedback: Material(
                  color: Colors.transparent,
                  child: SizedBox.square(dimension: tileSize, child: tile()),
                ),
                childWhenDragging: Center(
                  child: Icon(
                    Icons.open_with_rounded,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: onPreview == null ? null : () => onPreview!(id),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: candidates.isEmpty
                                ? null
                                : Border.all(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .primary,
                                    width: 2,
                                  ),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: tile(),
                        ),
                      ),
                    ),
                    if (index == 0)
                      Positioned(
                        left: 6,
                        top: 6,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .primaryContainer,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            child: Text(
                              '封面',
                              style: TextStyle(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onPrimaryContainer,
                                fontSize: 10,
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (item?.status == DraftMediaStatus.failed &&
                        onRetry != null)
                      Center(
                        child: IconButton.filledTonal(
                          tooltip: '${item!.error ?? '添加失败'}，重试 $name',
                          onPressed: () => onRetry!(item),
                          icon: const Icon(Icons.refresh, size: 17),
                        ),
                      ),
                    Positioned(
                      right: 1,
                      top: 1,
                      child: IconButton.filledTonal(
                        tooltip: '移除素材 ${index + 1}',
                        onPressed: () => onRemove(id),
                        icon: const Icon(Icons.close, size: 16),
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    },
  );
}

class _DraftMediaTile extends StatefulWidget {
  const _DraftMediaTile({
    required this.name,
    required this.item,
    required this.mediaId,
    required this.api,
    required this.cacheScope,
  });

  final String name;
  final DraftMediaItem? item;
  final String? mediaId;
  final ClaraApi api;
  final String? cacheScope;

  @override
  State<_DraftMediaTile> createState() => _DraftMediaTileState();
}

class _DraftMediaTileState extends State<_DraftMediaTile> {
  late var _preview = _loadPreview();

  Future<CapsuleMediaPreview>? _loadPreview() {
    final id = widget.mediaId;
    final scope = widget.cacheScope;
    if (id == null || scope == null || widget.item?.thumbnail != null) {
      return null;
    }
    return CapsuleMediaCache.shared.load(
      scope: scope,
      api: widget.api,
      mediaId: id,
    );
  }

  @override
  void didUpdateWidget(covariant _DraftMediaTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mediaId != widget.mediaId ||
        oldWidget.cacheScope != widget.cacheScope ||
        oldWidget.api != widget.api) {
      _preview = _loadPreview();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final item = widget.item;
    final failed = item?.status == DraftMediaStatus.failed;
    final status = failed
        ? item!.error ?? item.statusLabel
        : item?.statusLabel ?? '';
    final hasTransferSpeed =
        item?.status == DraftMediaStatus.importing && status.contains('\n');
    final active =
        item?.status == DraftMediaStatus.uploading ||
        item?.status == DraftMediaStatus.preparing ||
        item?.status == DraftMediaStatus.importing;
    Widget cover(Uint8List? image, {bool isVideo = false}) => image == null
        ? Center(
            child: Icon(
              isVideo ? Icons.play_circle_outline : Icons.image_outlined,
              color: colors.onSurfaceVariant,
              size: 30,
            ),
          )
        : Stack(
            fit: StackFit.expand,
            children: [
              Image.memory(image, fit: BoxFit.cover, gaplessPlayback: true),
              if (isVideo)
                const Positioned(
                  left: 6,
                  bottom: 25,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      shape: BoxShape.circle,
                    ),
                    child: Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 16,
                      ),
                    ),
                  ),
                ),
            ],
          );
    Widget localCover(String path) => Image.file(
      File(path),
      fit: BoxFit.cover,
      cacheWidth: 240,
      errorBuilder: (_, _, _) => cover(null),
    );
    final localPath = item?.isVideo == false
        ? item?.localPath ?? item?.previewPath
        : null;
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: ColoredBox(
        color: colors.surfaceContainerHighest,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (item?.thumbnail case final thumbnail?)
              FutureBuilder<Uint8List?>(
                future: thumbnail,
                builder: (context, snapshot) =>
                    snapshot.data == null && localPath != null
                    ? localCover(localPath)
                    : cover(snapshot.data, isVideo: item!.isVideo),
              )
            else if (localPath != null)
              localCover(localPath)
            else
              FutureBuilder<CapsuleMediaPreview>(
                future: _preview,
                builder: (context, snapshot) {
                  final preview = snapshot.data;
                  final id = widget.mediaId;
                  if (id != null &&
                      preview != null &&
                      !preview.isVideo &&
                      preview.thumbnail == null) {
                    return Image.network(
                      '${widget.api.baseUrl}/media/${Uri.encodeComponent(id)}',
                      headers: widget.api.mediaHeaders,
                      fit: BoxFit.cover,
                      cacheWidth: 240,
                      errorBuilder: (_, _, _) => cover(null),
                    );
                  }
                  return cover(
                    preview?.thumbnail,
                    isVideo: preview?.isVideo ?? item?.isVideo ?? false,
                  );
                },
              ),
            if (status.isNotEmpty)
              IgnorePointer(
                child: ColoredBox(color: colors.scrim.withValues(alpha: .38)),
              ),
            if (active)
              Center(
                child: SizedBox.square(
                  dimension: 22,
                  child: CircularProgressIndicator(
                    value: item?.progress,
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                ),
              ),
            Align(
              alignment: Alignment.bottomCenter,
              child: ColoredBox(
                color: failed
                    ? colors.errorContainer
                    : colors.scrim.withValues(alpha: .66),
                child: SizedBox(
                  width: double.infinity,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 3,
                      vertical: 4,
                    ),
                    child: DefaultTextStyle(
                      style: TextStyle(
                        color: failed ? colors.onErrorContainer : Colors.white,
                        fontSize: 11,
                      ),
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.ellipsis,
                      child: hasTransferSpeed
                          ? Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (final line in status.split('\n'))
                                  Text(line, maxLines: 1),
                              ],
                            )
                          : Text(
                              status.isEmpty ? widget.name : status,
                              maxLines: failed ? 2 : 1,
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.title,
    required this.detail,
    this.action,
    this.onPressed,
  });

  final String title;
  final String detail;
  final String? action;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 56),
      child: Column(
        children: [
          const Icon(Icons.auto_awesome_outlined, size: 40, color: _blue),
          const SizedBox(height: 14),
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 7),
          Text(detail, textAlign: TextAlign.center),
          if (action != null && onPressed != null) ...[
            const SizedBox(height: 18),
            FilledButton(onPressed: onPressed, child: Text(action!)),
          ],
        ],
      ),
    ),
  );
}

bool _isNetworkUnavailable(Object error) =>
    error is SocketException ||
    error is HttpException ||
    error is HandshakeException ||
    error is TimeoutException;

String _message(Object error) {
  if (error is HttpException) return error.message;
  return '连接失败，请检查实例地址和网络';
}

String _loginMessage(Object error) {
  if (error is ClaraApiException) {
    switch (error.data?['code']) {
      case 'ip_not_allowed':
      case 'ip_banned':
        return '当前网络无法登录，请联系管理员。';
      case 'rate_limited':
        final seconds = error.data?['retryAfterSeconds'];
        if (seconds is num && seconds > 0) {
          return '登录尝试过多，请在 ${seconds.ceil()} 秒后重试。';
        }
        return '登录尝试过多，请稍后重试。';
    }
  }
  return _message(error);
}

String _dateLabel(DateTime? date) {
  if (date == null) return '今天';
  return '${date.year}年${date.month}月${date.day}日';
}

String? _capsuleElapsed(DateTime? start, DateTime? event) {
  if (start == null || event == null) return null;
  final delta = DateTime.utc(
    event.year,
    event.month,
    event.day,
  ).difference(DateTime.utc(start.year, start.month, start.day)).inDays;
  final days = delta.abs();
  final years = days ~/ 365;
  final months = (days % 365) ~/ 30;
  final remaining = (days % 365) % 30;
  final duration = [
    if (years > 0) '$years 年',
    if (months > 0) '$months 个月',
    if (remaining > 0 || days == 0) '$remaining 天',
  ].join(' ');
  return delta < 0 ? '$duration 前' : duration;
}

String _timelineTimingLabel(Timeline timeline) {
  final start = timeline.countingStart;
  if (start == null) return '未设置计时起点';
  return '${_elapsed(start)} · ${_dateLabel(start)} 开始';
}

String _elapsed(DateTime date) {
  final today = DateTime.now();
  final years =
      today.year -
      date.year -
      ((today.month < date.month ||
              (today.month == date.month && today.day < date.day))
          ? 1
          : 0);
  if (years > 0) return '$years 年';
  final months = (today.year - date.year) * 12 + today.month - date.month;
  if (months > 0) return '$months 个月';
  final days = today
      .difference(DateTime(date.year, date.month, date.day))
      .inDays;
  return '${days < 0 ? 0 : days} 天';
}

CapsuleItem _withCapsuleCounts(
  CapsuleItem item, {
  required int likes,
  int? comments,
  bool? likedByMe,
}) {
  if (item.likes == likes &&
      (comments == null || item.comments == comments) &&
      (likedByMe == null || item.likedByMe == likedByMe)) {
    return item;
  }
  return CapsuleItem.fromJson({
    ...item.toJson(),
    'likes': likes,
    'comments': comments ?? item.comments,
    'likedByMe': likedByMe ?? item.likedByMe,
  });
}

String _relativeTime(dynamic value) {
  final date = value is num
      ? DateTime.fromMillisecondsSinceEpoch(value.toInt())
      : DateTime.tryParse('$value');
  if (date == null) return '刚刚';
  final diff = DateTime.now().difference(date);
  if (diff.inMinutes < 1) return '刚刚';
  if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
  if (diff.inDays < 1) return '${diff.inHours} 小时前';
  if (diff.inDays < 30) return '${diff.inDays} 天前';
  return _dateLabel(date);
}

String _shortMediaName(String value) {
  final filename = value.split('/').last;
  return filename.length > 22 ? '${filename.substring(0, 19)}…' : filename;
}
