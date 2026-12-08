import 'dart:io';

import 'package:clara_app/api.dart';
import 'package:clara_app/instance_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _SecurityApi extends ClaraApi {
  _SecurityApi({this.role = 'administrator'})
    : super(baseUrl: 'https://instance.example/api/v1');

  final String role;
  final calls = <(String, Uri, Object?)>[];
  var reauthenticated = false;
  var sourceVerified = true;
  var sourceOffline = false;

  Map<String, dynamic> policy = {
    'version': 1,
    'allowlistEnabled': false,
    'allowlist': <Map<String, dynamic>>[],
    'autoBanEnabled': false,
    'threshold': 8,
    'windowMinutes': 15,
    'banMinutes': 15,
  };

  @override
  Future<Map<String, dynamic>> me() async => {'role': role};

  @override
  Future<Map<String, dynamic>> instance() async => {'name': '家庭实例'};

  @override
  Future<Map<String, dynamic>> instanceAdminJson(
    String method,
    String path, {
    Object? body,
  }) async {
    final uri = Uri.parse(path);
    calls.add((method, uri, body));
    switch ((method, uri.path)) {
      case ('GET', '/security/login-events'):
        final secondPage = uri.queryParameters.containsKey('cursor');
        return {
          'items': [
            {
              'id': secondPage ? 'id-2' : 'id-1',
              'account': secondPage ? 'member' : 'admin',
              'ip': '192.0.2.2',
              'at': '2026-11-28T13:00:00Z',
              'client': 'app',
              'result': secondPage ? 'invalid_credentials' : 'success',
            },
          ],
          'nextCursor': secondPage ? '' : 'page-2',
        };
      case ('GET', '/security/source'):
        if (sourceOffline) throw const SocketException('Network unavailable');
        return {
          'ip': '192.0.2.1',
          'verified': sourceVerified,
          'mode': sourceVerified ? 'trusted_proxy' : 'unverified',
        };
      case ('GET', '/security/ip-policy'):
        return {...policy};
      case ('GET', '/security/ip-bans'):
        return {'items': []};
      case ('POST', '/security/reauth'):
        reauthenticated = (body! as Map)['password'] == 'example-pass';
        return {};
      case ('PUT', '/security/ip-policy'):
        if (!reauthenticated) {
          throw ClaraApiException('需要重新验证', 403, {'code': 'reauth_required'});
        }
        policy = {...(body! as Map<String, dynamic>), 'version': 2};
        return {...policy};
      default:
        throw StateError('Unexpected security request $method $path');
    }
  }
}

Future<void> _bringIntoView(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      180,
      maxScrolls: 15,
      scrollable: find
          .descendant(
            of: find.byKey(const PageStorageKey('login-security-policy')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('only an instance administrator sees the security entry', (
    tester,
  ) async {
    final api = _SecurityApi(role: 'member');
    await tester.pumpWidget(MaterialApp(home: InstanceSettingsPage(api: api)));
    await tester.pumpAndSettle();

    expect(find.text('登录安全'), findsNothing);
    expect(api.calls, isEmpty);
  });

  testWidgets('loads login records and requests another page with its cursor', (
    tester,
  ) async {
    final api = _SecurityApi();
    await tester.pumpWidget(MaterialApp(home: InstanceSettingsPage(api: api)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录安全'));
    await tester.pumpAndSettle();

    expect(find.text('家庭实例'), findsOneWidget);
    expect(find.text('admin · 登录成功'), findsOneWidget);
    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();
    expect(find.text('member · 凭证校验失败'), findsOneWidget);
    expect(api.calls.last.$2.queryParameters['cursor'], 'page-2');
  });

  testWidgets('shows compact dark-mode recovery commands and copies one', (
    tester,
  ) async {
    final api = _SecurityApi();
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: InstanceSettingsPage(api: api),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录安全'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('IP 限制'));
    await tester.pumpAndSettle();

    const command =
        'docker compose exec clara /app/clara security disable-allowlist';
    expect(find.text(command), findsNothing);
    await tester.tap(find.text('无法登录时恢复访问'));
    await tester.pumpAndSettle();
    final commandText = find.text(command);
    expect(tester.getSize(commandText).height, lessThan(100));
    final copy = find.byTooltip('复制命令：关闭允许列表');
    await _bringIntoView(tester, copy);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(copied, command);
    expect(find.text('命令已复制'), findsOneWidget);
  });

  testWidgets('automatic ban becomes available after rechecking the proxy', (
    tester,
  ) async {
    final api = _SecurityApi()..sourceVerified = false;
    await tester.pumpWidget(MaterialApp(home: InstanceSettingsPage(api: api)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录安全'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('IP 限制'));
    await tester.pumpAndSettle();

    final automatic = find.widgetWithText(SwitchListTile, '密码多次错误时封禁来源 IP');
    final recheck = find.text('重新检测来源');
    await _bringIntoView(tester, recheck);
    expect(tester.widget<SwitchListTile>(automatic).onChanged, isNull);

    api.sourceVerified = true;
    await tester.tap(recheck);
    await tester.pumpAndSettle();
    expect(find.text('重新检测来源'), findsNothing);
    await _bringIntoView(tester, automatic);
    await tester.tap(automatic);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(automatic).value, true);
  });

  testWidgets(
    'reports connection failures separately from an unverified source',
    (tester) async {
      final api = _SecurityApi();
      await tester.pumpWidget(
        MaterialApp(home: InstanceSettingsPage(api: api)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('登录安全'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('IP 限制'));
      await tester.pumpAndSettle();
      expect(find.text('可信反代'), findsOneWidget);

      api.sourceOffline = true;
      await tester.tap(find.text('重新检测'));
      await tester.pumpAndSettle();
      expect(find.text('来源检测失败'), findsOneWidget);
      expect(find.text('无法连接实例检测来源，请检查当前网络后重试。'), findsOneWidget);
      expect(find.text('来源未确认'), findsNothing);
      expect(find.text('启用 IP 限制前，请核对代理配置和登录来源。'), findsNothing);

      api.sourceOffline = false;
      await tester.tap(find.text('重新检测'));
      await tester.pumpAndSettle();
      expect(find.text('可信反代'), findsOneWidget);
      expect(find.text('来源检测失败'), findsNothing);
    },
  );

  testWidgets('IP policy input outlines and range labels stay separated', (
    tester,
  ) async {
    final api = _SecurityApi();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 760);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          inputDecorationTheme: const InputDecorationTheme(
            filled: true,
            fillColor: Colors.white,
            border: OutlineInputBorder(borderSide: BorderSide.none),
          ),
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(1.35)),
          child: child!,
        ),
        home: InstanceSettingsPage(api: api),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录安全'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('IP 限制'));
    await tester.pumpAndSettle();

    final threshold = find.widgetWithText(TextField, '失败次数');
    final window = find.widgetWithText(TextField, '统计窗口（分钟）');
    final duration = find.widgetWithText(TextField, '封禁时长（分钟）');
    await _bringIntoView(tester, threshold);

    void expectSeparatedFields() {
      for (final (input, range) in [
        (threshold, '1–20'),
        (window, '1–60'),
        (duration, '1–1440'),
      ]) {
        final decoration = tester.widget<TextField>(input).decoration!;
        expect(decoration.filled, isFalse);
        expect(
          (decoration.border as OutlineInputBorder).borderSide,
          isNot(BorderSide.none),
        );
        expect(
          tester.getRect(input).bottom,
          lessThan(tester.getRect(find.text('范围 $range')).top),
        );
      }
      expect(
        tester.getRect(find.text('范围 1–20')).bottom,
        lessThan(tester.getRect(window).top),
      );
      expect(
        tester.getRect(find.text('范围 1–60')).bottom,
        lessThan(tester.getRect(duration).top),
      );
    }

    expectSeparatedFields();
    await tester.enterText(threshold, '0');
    final save = find.text('保存规则');
    await _bringIntoView(tester, save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('请输入 1–20 的整数'), findsOneWidget);
    expectSeparatedFields();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'confirms an allowlist and retries saving after reauthentication',
    (tester) async {
      final api = _SecurityApi();
      await tester.pumpWidget(
        MaterialApp(home: InstanceSettingsPage(api: api)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('登录安全'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('IP 限制'));
      await tester.pumpAndSettle();

      await _bringIntoView(tester, find.text('添加当前 IP'));
      await tester.tap(find.text('添加当前 IP'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      await _bringIntoView(tester, find.byType(SwitchListTile).first);
      await tester.tap(find.text('仅允许列表内的 IP 登录'));
      await tester.pumpAndSettle();

      final automaticSwitch = find.text('密码多次错误时封禁来源 IP');
      await _bringIntoView(tester, automaticSwitch);
      await tester.tap(automaticSwitch);
      await tester.pumpAndSettle();

      final thresholdField = find.widgetWithText(TextField, '失败次数');
      await _bringIntoView(tester, thresholdField);
      await tester.enterText(thresholdField, '5');

      await _bringIntoView(tester, find.text('保存规则'));
      await tester.tap(find.text('保存规则'));
      await tester.pumpAndSettle();
      expect(find.text('确认登录允许列表'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '保存规则').last);
      await tester.pumpAndSettle();
      expect(find.text('重新验证身份'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, '当前账号密码'),
        'example-pass',
      );
      await tester.tap(find.text('验证'));
      await tester.pumpAndSettle();
      expect(api.policy['allowlistEnabled'], true);
      expect(api.policy['allowlist'], [
        {'cidr': '192.0.2.1', 'note': ''},
      ]);
      expect(api.policy['threshold'], 5);
      expect(api.policy['autoBanEnabled'], true);
    },
  );
}
