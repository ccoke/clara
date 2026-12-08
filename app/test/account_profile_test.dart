import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:clara_app/account_profile.dart';
import 'package:clara_app/api.dart';
import 'package:clara_app/avatar_crop.dart';
import 'package:clara_app/main.dart';
import 'package:clara_app/offline_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _ProfileApi extends ClaraApi {
  _ProfileApi() : super(baseUrl: 'https://example.test/api/v1');

  String? savedName;
  int logoutCount = 0;

  @override
  Future<List<Timeline>> timelines() async => [];

  @override
  Future<List<Map<String, dynamic>>> notifications() async => [];

  @override
  Future<void> logout() async => logoutCount++;

  @override
  Future<Map<String, dynamic>> updateProfile(String name) async {
    savedName = name;
    return {'login': 'clara-user', 'name': name};
  }
}

void main() {
  testWidgets('确认退出后才撤销会话，取消会保留当前页面', (tester) async {
    const storage = MethodChannel('clara/storage');
    final root = Directory.systemTemp.createTempSync('clara-logout-test-');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(storage, (call) async => root.path);
    addTearDown(() {
      messenger.setMockMethodCallHandler(storage, null);
      root.deleteSync(recursive: true);
    });

    final api = _ProfileApi();
    await tester.runAsync(() async {
      final store = await OfflineStore.open(
        server: api.baseUrl,
        instanceId: 'instance',
        userId: 'user',
        historyGeneration: 1,
        permissionRevision: 1,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: HomePage(
            api: api,
            user: const {'id': 'user'},
            offlineStore: store,
          ),
        ),
      );
      await tester.tap(find.text('我的'));
      await tester.pumpAndSettle();
      expect(find.text('清理素材缓存'), findsNothing);

      final logout = find.text('退出登录');
      await tester.ensureVisible(logout);
      await tester.tap(logout);
      await tester.pumpAndSettle();
      expect(find.text('确认退出'), findsOneWidget);
      expect(api.logoutCount, 0);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(HomePage), findsOneWidget);
      expect(api.logoutCount, 0);

      await tester.tap(logout);
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认退出'));
      final loginAddress = find.text('Clara 实例地址');
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (loginAddress.evaluate().isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expect(loginAddress, findsOneWidget);
      expect(find.byType(LoginPage), findsOneWidget);
      expect(find.byType(HomePage), findsNothing);
      expect(api.logoutCount, 1);
    });
  });

  testWidgets('登录账号在称呼上方且只读', (tester) async {
    final api = _ProfileApi();
    await tester.pumpWidget(
      MaterialApp(
        home: AccountProfilePage(
          api: api,
          user: const {'login': 'clara-user', 'name': '家庭成员'},
          onChanged: (_) async {},
        ),
      ),
    );
    final account = find.byType(TextField).first;
    final name = find.byType(TextField).last;
    expect(tester.widget<TextField>(account).readOnly, isTrue);
    expect(tester.widget<TextField>(account).controller?.text, 'clara-user');
    expect(tester.getTopLeft(account).dy, lessThan(tester.getTopLeft(name).dy));
    await tester.enterText(name, '新称呼');
    await tester.tap(find.text('保存资料'));
    await tester.pumpAndSettle();
    expect(api.savedName, '新称呼');
  });

  testWidgets('修改密码时三个字段可分别显示和隐藏', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: AccountProfilePage(
          api: _ProfileApi(),
          user: const {'login': 'clara-user', 'name': '家庭成员'},
          onChanged: (_) async {},
        ),
      ),
    );
    await tester.tap(find.text('修改密码'));
    await tester.pumpAndSettle();

    final fields = find.byType(TextField);
    const labels = ['当前密码', '新密码', '确认新密码'];
    expect(
      tester.widgetList<TextField>(fields).map((field) => field.obscureText),
      [true, true, true],
    );

    for (var index = 0; index < labels.length; index++) {
      final label = labels[index];
      final field = fields.at(index);
      await tester.enterText(field, 'sample-$index');
      await tester.tap(find.byTooltip('显示$label'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).obscureText, isFalse);
      expect(tester.widget<TextField>(field).controller?.text, 'sample-$index');
      await tester.tap(find.byTooltip('隐藏$label'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).obscureText, isTrue);
    }
  });

  testWidgets('头像裁剪导出拖动、缩放后的区域', (tester) async {
    final fixtureDir = Directory.systemTemp.createTempSync(
      'clara-avatar-test-',
    );
    addTearDown(() => fixtureDir.deleteSync(recursive: true));
    final file = File('${fixtureDir.path}/original.png');
    await tester.runAsync(() => _writeFixture(file));

    final completed = Completer<Uint8List?>();
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                final result = await Navigator.of(context).push<Uint8List>(
                  MaterialPageRoute(
                    builder: (_) => AvatarCropPage(path: file.path),
                  ),
                );
                completed.complete(result);
              },
              child: const Text('更换头像'),
            ),
          ),
        ),
      ),
    );

    final canvas = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == '头像裁剪区域',
    );
    await tester.runAsync(() async {
      await tester.tap(find.text('更换头像'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (canvas.evaluate().isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    expect(canvas, findsOneWidget);
    final slider = find.byType(Slider);
    await tester.tapAt(tester.getTopRight(slider) + const Offset(-8, 20));
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(slider).value, closeTo(4, 0.15));
    final finger = await tester.startGesture(tester.getCenter(canvas));
    await finger.moveBy(const Offset(-45, 0));
    await finger.moveBy(const Offset(-130, 0));
    await finger.up();
    await tester.pumpAndSettle();

    final output = await tester.runAsync(() async {
      await tester.tap(find.text('使用此头像'));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!completed.isCompleted && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(find.text('无法裁剪照片，请重试'), findsNothing);
      expect(completed.isCompleted, isTrue);
      return completed.future;
    });
    expect(output, isNotNull);
    await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(output!);
      final image = (await codec.getNextFrame()).image;
      try {
        expect((image.width, image.height), (512, 512));
        final pixels = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        expect(pixels!.getUint32((256 * image.width + 256) * 4), 0x0000ffff);
      } finally {
        image.dispose();
        codec.dispose();
      }
    });
    await tester.pumpAndSettle();
  });
}

Future<void> _writeFixture(File file) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawColor(const Color(0xff0000ff), BlendMode.src);
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 425, 400),
    Paint()..color = Colors.red,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(800, 400);
  try {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    await file.writeAsBytes(Uint8List.sublistView(png!));
  } finally {
    image.dispose();
    picture.dispose();
  }
}
