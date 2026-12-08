import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:clara_app/api.dart';
import 'package:clara_app/cached_avatar.dart';
import 'package:clara_app/capsule_comments.dart';
import 'package:clara_app/capsule_gallery.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _LocalHttpOverrides extends HttpOverrides {}

class _CapsuleApi extends ClaraApi {
  _CapsuleApi() : super(baseUrl: 'http://127.0.0.1:1');

  List<String> lastMentions = [];
  String? savedOriginal;

  final entries = <Map<String, dynamic>>[
    {
      'id': 'c1',
      'userId': 'family',
      'avatarVersion': 'new-avatar',
      'userName': '家人',
      'body': '原评论',
    },
    {'id': 'c2', 'parentId': 'c1', 'userName': '成员甲', 'body': '已显示回复'},
    {'id': 'c3', 'parentId': 'c2', 'userName': '成员乙', 'body': '折叠的回复'},
  ];

  @override
  Future<String> mediaContentType(String mediaId) async => 'image/png';

  @override
  Future<void> saveOriginalMediaToAlbum(
    String mediaId, {
    void Function(double)? onProgress,
  }) async {
    savedOriginal = mediaId;
  }

  @override
  Future<List<Map<String, dynamic>>> comments(String capsuleId) async =>
      List.of(entries);

  @override
  Future<void> comment(
    String capsuleId,
    String body, {
    String? parentId,
    List<String> mentionIds = const [],
    List<String> mediaIds = const [],
  }) async {
    lastMentions = mentionIds;
    entries.add({'id': 'c4', 'parentId': parentId, 'body': body});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'saves original bytes with the server filename and cleans staging',
    () async {
      const album = MethodChannel('clara/local_gallery');
      const storage = MethodChannel('clara/storage');
      final cache = Directory.systemTemp.createTempSync('clara-album-test');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      addTearDown(() => cache.deleteSync(recursive: true));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() {
        messenger.setMockMethodCallHandler(album, null);
        messenger.setMockMethodCallHandler(storage, null);
      });
      final albumCalls = <MethodCall>[];
      final files = <List<int>>[];
      final original = List.generate(50000, (i) => i % 256);
      final requested = <(String, String?, String?)>[];
      server.listen((request) async {
        requested.add((
          request.uri.path,
          request.uri.queryParameters['download'],
          request.headers.value(HttpHeaders.authorizationHeader),
        ));
        if (request.uri.path.endsWith('/missing')) {
          request.response.statusCode = HttpStatus.notFound;
        } else {
          request.response.headers.contentType = ContentType(
            'video',
            'quicktime',
          );
          request.response.headers.set(
            'content-disposition',
            "attachment; filename*=utf-8''%E6%97%85%E8%A1%8C.mov",
          );
          request.response.contentLength = original.length;
          request.response.add(original);
        }
        await request.response.close();
      });
      messenger.setMockMethodCallHandler(storage, (_) async => cache.path);
      messenger.setMockMethodCallHandler(album, (call) async {
        albumCalls.add(call);
        if (call.method == 'saveOriginal') {
          files.add(File(call.arguments['path'] as String).readAsBytesSync());
        }
        return null;
      });
      final api = ClaraApi(
        baseUrl: 'http://127.0.0.1:${server.port}/api/v1',
        token: 'test-token',
      );
      final progress = <double>[];
      await HttpOverrides.runWithHttpOverrides(
        () => api.saveOriginalMediaToAlbum('video', onProgress: progress.add),
        _LocalHttpOverrides(),
      );
      expect(requested.single, (
        '/api/v1/media/video',
        '1',
        'Bearer test-token',
      ));
      expect(albumCalls.map((call) => call.method), [
        'requestSaveAccess',
        'saveOriginal',
      ]);
      expect(albumCalls.last.arguments['mimeType'], 'video/quicktime');
      expect(albumCalls.last.arguments['name'], '旅行.mov');
      expect(files.single, original);
      expect(progress.last, 1);
      expect(cache.listSync(), isEmpty);

      await expectLater(
        HttpOverrides.runWithHttpOverrides(
          () => api.saveOriginalMediaToAlbum('missing'),
          _LocalHttpOverrides(),
        ),
        throwsA(isA<HttpException>()),
      );
      expect(files, hasLength(1));
      expect(cache.listSync(), isEmpty);
    },
  );
  for (final grid in [false, true]) {
    testWidgets('swipes both directions from the selected tile (grid: $grid)', (
      tester,
    ) async {
      final api = _CapsuleApi();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: 365,
                child: CapsuleGallery(
                  api: api,
                  mediaIds: const ['m1', 'm2', 'm3', 'm4'],
                  grid: grid,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final first = find.byKey(const ValueKey('m1'));
      final second = find.byKey(const ValueKey('m2'));
      final third = find.byKey(const ValueKey('m3'));
      expect(tester.getTopLeft(second).dy, tester.getTopLeft(first).dy);
      expect(
        tester.getTopLeft(third).dx,
        greaterThan(tester.getTopLeft(second).dx),
      );
      if (grid) {
        final fourth = find.byKey(const ValueKey('m4'));
        expect(tester.getTopLeft(fourth).dx, tester.getTopLeft(first).dx);
        expect(
          tester.getTopLeft(fourth).dy,
          greaterThan(tester.getTopLeft(first).dy),
        );
      }

      await tester.tap(second);
      await tester.pumpAndSettle();
      expect(find.text('2 / 4'), findsOneWidget);
      final viewer = find.byType(PageView);
      final retry = find.text('原图加载失败，点击重试');
      expect(retry, findsOneWidget);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(retry, findsOneWidget);
      await tester.drag(viewer, const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(find.text('3 / 4'), findsOneWidget);
      await tester.tap(find.byTooltip('保存原素材到相册'));
      await tester.pumpAndSettle();
      expect(api.savedOriginal, 'm3');
      await tester.drag(viewer, const Offset(600, 0));
      await tester.pumpAndSettle();
      expect(find.text('2 / 4'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'swiping shows the next cached photo while its original is unavailable',
    (tester) async {
      const scope = 'gallery-test';
      const channel = MethodChannel('clara/storage');
      final cache = Directory.systemTemp.createTempSync('clara-gallery-test');
      final folder = Directory('${cache.path}/clara_capsule_media_v1')
        ..createSync();
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => cache.path);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        cache.deleteSync(recursive: true);
      });

      final thumbnails = await tester.runAsync(() async {
        final thumbnails = <String, Uint8List>{};
        for (final (id, color) in [
          ('first', Colors.red),
          ('second', Colors.blue),
        ]) {
          final recorder = ui.PictureRecorder();
          ui.Canvas(recorder).drawColor(color, BlendMode.src);
          final picture = recorder.endRecording();
          final image = await picture.toImage(1, 1);
          final data = (await image.toByteData(
            format: ui.ImageByteFormat.png,
          ))!;
          final bytes = Uint8List.sublistView(data);
          final key = base64Url.encode(utf8.encode(jsonEncode([scope, id])));
          File('${folder.path}/$key.preview').writeAsBytesSync([2, ...bytes]);
          thumbnails[id] = bytes;
          image.dispose();
          picture.dispose();
        }
        return thumbnails;
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CapsuleGallery(
              api: _CapsuleApi(),
              mediaIds: const ['first', 'second'],
              cacheScope: scope,
            ),
          ),
        ),
      );

      Finder previewIn(Finder parent, String id) => find.descendant(
        of: parent,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Image &&
              widget.image is MemoryImage &&
              listEquals((widget.image as MemoryImage).bytes, thumbnails![id]),
        ),
      );

      Future<void> waitFor(Finder finder) async {
        for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(finder, findsOneWidget);
      }

      final first = find.byKey(const ValueKey('first'));
      await waitFor(previewIn(first, 'first'));
      await tester.tap(first);
      final viewer = find.byType(PageView);
      await waitFor(previewIn(viewer, 'first'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.drag(viewer, const Offset(-600, 0));
      await waitFor(previewIn(viewer, 'second'));
      expect(find.text('2 / 2'), findsOneWidget);
    },
  );

  testWidgets('detail shows existing comments and refreshes after a reply', (
    tester,
  ) async {
    final api = _CapsuleApi();
    var posted = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              const SliverToBoxAdapter(child: Text('胶囊内容')),
              CapsuleComments(
                api: api,
                capsuleId: 'capsule',
                anchor: GlobalKey(),
                membersLoader: () async => [
                  {'id': 'user-b', 'name': '家人乙'},
                ],
                onPosted: () => posted++,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('原评论')).dy,
      greaterThan(tester.getBottomLeft(find.text('胶囊内容')).dy),
    );
    final avatars = tester.widgetList<CachedAvatarImage>(
      find.byType(CachedAvatarImage),
    );
    expect(
      avatars.any(
        (image) => image.url.endsWith(
          '/capsules/capsule/comment-avatars/family?v=new-avatar',
        ),
      ),
      isTrue,
    );
    expect(find.text('共 3 条评论'), findsOneWidget);
    expect(find.text('折叠的回复'), findsNothing);
    await tester.tap(find.text('展开 1 条回复'));
    await tester.pumpAndSettle();
    expect(find.text('折叠的回复'), findsOneWidget);
    expect(find.text('回复 @成员甲'), findsOneWidget);
    await tester.tap(find.text('收起回复'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('回复').first);
    await tester.pumpAndSettle();
    expect(find.text('回复 @家人'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '新回复');
    await tester.pump();
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('共 4 条评论'), findsOneWidget);
    expect(find.text('原评论'), findsOneWidget);
    expect(find.text('新回复'), findsOneWidget);
    expect(api.entries.last['parentId'], 'c1');
    expect(posted, 1);

    await tester.tap(find.text('写下你的回应'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('提及成员'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('家人乙'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller?.text,
      '@家人乙 ',
    );
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(api.lastMentions, ['user-b']);
    expect(posted, 2);
  });
}
