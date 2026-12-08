import 'package:clara_app/local_gallery.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const channel = MethodChannel('clara/local_gallery');

  testWidgets(
    'system picker returns references without exporting selected files',
    (tester) async {
      final calls = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return [
          {
            'id': 'content://documents/clip',
            'name': 'clip.mp4',
            'kind': 'video',
          },
          {
            'id': 'content://documents/photo',
            'name': 'photo.jpg',
            'kind': 'image',
          },
        ];
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final assets = await pickSystemGallery();
      expect(calls, ['pickSystem']);
      expect(assets?.map((asset) => asset.id), [
        'content://documents/clip',
        'content://documents/photo',
      ]);
      expect(assets?.first.isVideo, isTrue);
    },
  );

  testWidgets('gallery keeps selection order through previews and filters', (
    tester,
  ) async {
    final media = [
      {'id': 'content://media/p1', 'name': '第一张', 'kind': 'image'},
      {'id': 'content://media/p2', 'name': '第二张', 'kind': 'image'},
      {
        'id': 'content://media/v1',
        'name': '视频',
        'kind': 'video',
        'durationMs': 15000,
      },
    ];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'access') return 'limited';
      if (call.method == 'list') {
        final kind = call.arguments['kind'];
        return media
            .where((item) => kind == 'all' || item['kind'] == kind)
            .toList();
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    LocalGalleryResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showLocalGallery(context),
              child: const Text('从相册选择'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('从相册选择'));
    await tester.pumpAndSettle();
    expect(find.text('仅显示已授权的素材'), findsOneWidget);
    expect(find.text('0:15'), findsOneWidget);
    await tester.tap(find.byTooltip('选择 第二张'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('照片'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('选择 视频'), findsNothing);
    await tester.tap(find.byTooltip('选择 第一张'));
    await tester.pumpAndSettle();
    expect(find.text('完成（2）'), findsOneWidget);

    await tester.tap(find.text('预览'));
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    expect(find.byTooltip('取消选择 第二张'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-580, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.byTooltip('取消选择 第一张'), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.text('完成（2）'));
    await tester.pumpAndSettle();
    expect(result?.useSystemPicker, isFalse);
    expect(result?.assets.map((asset) => asset.name), ['第二张', '第一张']);
  });

  testWidgets('choosing the system picker does not request library access', (
    tester,
  ) async {
    final calls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return 'denied';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    LocalGalleryResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await showLocalGallery(context),
            child: const Text('相册'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('相册'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('使用系统选择器'));
    await tester.pumpAndSettle();
    expect(result?.useSystemPicker, isTrue);
    expect(calls, ['access']);
  });
}
