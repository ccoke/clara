import 'dart:convert';
import 'dart:io';

import 'package:clara_app/api.dart';
import 'package:clara_app/instance_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _LocalHttpOverrides extends HttpOverrides {}

class _SettingsApi extends ClaraApi {
  _SettingsApi(this.role) : super(baseUrl: 'https://example.test/api/v1');

  final String role;
  final calls = <(String method, String path, Object? body)>[];
  final sources = <Map<String, dynamic>>[];
  String? webDavTestError;
  String? albumDiscoveryError;
  List<Map<String, dynamic>> albumCandidates = [];
  List<Map<String, dynamic>> hlsRecords = [];
  Map<String, dynamic>? hlsBatch;

  @override
  Future<Map<String, dynamic>> me() async => {'role': role};

  @override
  Future<Map<String, dynamic>> instanceAdminJson(
    String method,
    String path, {
    Object? body,
  }) async {
    calls.add((method, path, body));
    if (path == '/settings/share-statistics') {
      return {'enabled': true, 'retentionDays': 30};
    }
    if (path == '/integrations') {
      return {'webdav': sources.map(Map<String, dynamic>.of).toList()};
    }
    if (path == '/integrations/feishu-webhook' && method == 'GET') {
      return {
        'enabled': false,
        'url': 'https://open.feishu.cn/open-apis/bot/v2/hook/saved',
        'events': ['comment'],
      };
    }
    if (path == '/integrations/ai-copy/test') {
      return {'ok': true, 'elapsedMs': 120};
    }
    if (path == '/integrations/webdav-hls/nas/batch') {
      if (method == 'POST') {
        final action = (body! as Map)['action'];
        hlsBatch = {
          ...?hlsBatch,
          'id': 'batch',
          'status': switch (action) {
            'scan' => 'scanning',
            'start' || 'resume' => 'running',
            'pause' => 'pausing',
            _ => 'cancelled',
          },
        };
      }
      return {'batch': hlsBatch};
    }
    if (path == '/integrations/webdav-hls/nas') {
      return {'items': hlsRecords};
    }
    if (path == '/integrations/webdav/test') {
      if (webDavTestError case final error?) throw HttpException(error);
      return {};
    }
    if (path == '/integrations/ai-album/discover') {
      if (albumDiscoveryError case final error?) throw HttpException(error);
      return {'candidates': albumCandidates};
    }
    if (path == '/integrations/webdav' && method == 'POST') {
      final draft = Map<String, dynamic>.of(body! as Map<String, dynamic>);
      final passwordSet = (draft.remove('password') as String).isNotEmpty;
      final source = {
        ...draft,
        'id': 'new-source',
        'enabled': true,
        'passwordSet': passwordSet,
      };
      sources.insert(0, source);
      return Map.of(source);
    }
    return {};
  }
}

const _albumCandidate = {
  'databasePath': '/fnnas/photo.db',
  'nasUid': '1000',
  'mediaRoot': '/photos/archive',
  'webdavSourceId': 'nas',
  'webdavSourceName': '家庭 NAS',
};

Future<_SettingsApi> _openAlbum(
  WidgetTester tester, {
  List<Map<String, dynamic>> candidates = const [_albumCandidate],
  String? error,
}) async {
  final api = _SettingsApi('administrator')
    ..sources.add({'id': 'nas', 'name': '家庭 NAS', 'enabled': true})
    ..albumCandidates = candidates
    ..albumDiscoveryError = error;
  await tester.pumpWidget(
    MaterialApp(
      home: InstanceSettingsPage(
        api: api,
        initialSection: InstanceSettingSection.album,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return api;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Feishu shows the saved URL and tests the edited URL', (
    tester,
  ) async {
    final api = _SettingsApi('administrator');
    await tester.pumpWidget(
      MaterialApp(
        home: InstanceSettingsPage(
          api: api,
          initialSection: InstanceSettingSection.feishu,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final input = find.byType(TextField);
    final urlField = tester.widget<TextField>(input);
    expect(urlField.obscureText, isFalse);
    expect(urlField.controller?.text, endsWith('/saved'));
    const draft = 'https://open.feishu.cn/open-apis/bot/v2/hook/draft';
    await tester.enterText(input, draft);
    await tester.tap(find.text('发送测试消息'));
    await tester.pumpAndSettle();
    final (method, path, body) = api.calls.last;
    expect((method, path), ('POST', '/integrations/feishu-webhook/test'));
    expect(body, {'url': draft});
    expect(find.text('测试消息已发送，请在飞书群里查看。'), findsOneWidget);
    expect(api.calls.where((call) => call.$1 == 'PUT'), isEmpty);
  });

  testWidgets('AI copy tests the draft without saving', (tester) async {
    final api = _SettingsApi('administrator');
    await tester.pumpWidget(
      MaterialApp(
        home: InstanceSettingsPage(
          api: api,
          initialSection: InstanceSettingSection.copy,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('OpenAI 兼容接口'));
    await tester.pumpAndSettle();
    expect(find.text('Anthropic'), findsOneWidget);
    expect(find.textContaining('ChatGPT'), findsNothing);
    await tester.tap(find.text('Anthropic'));
    await tester.pumpAndSettle();

    final fields = find.byType(TextField);
    await tester.enterText(fields.at(1), 'draft-model');
    await tester.enterText(fields.at(2), 'draft-key');
    final button = find.text('测试 API');
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    final (method, path, body) = api.calls.last;
    expect((method, path), ('POST', '/integrations/ai-copy/test'));
    expect(body, {
      'provider': 'anthropic',
      'endpoint': 'https://api.anthropic.com/v1',
      'model': 'draft-model',
      'apiKey': 'draft-key',
    });
    expect(api.calls.where((call) => call.$1 == 'PUT'), isEmpty);
    expect(find.text('API 测试通过 · 120 毫秒'), findsWidgets);
  });

  testWidgets('AI album enables its single match with one tap', (tester) async {
    final api = await _openAlbum(tester);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('检测并启用'));
    await tester.pumpAndSettle();

    final (discoverMethod, discoverPath, discoverBody) = api.calls[1];
    expect(
      (discoverMethod, discoverPath),
      ('POST', '/integrations/ai-album/discover'),
    );
    expect(discoverBody, {'databasePath': '/fnnas/photo.db'});
    final (saveMethod, savePath, saveBody) = api.calls.last;
    expect((saveMethod, savePath), ('PUT', '/integrations/ai-album'));
    expect(saveBody, {
      'databasePath': '/fnnas/photo.db',
      'nasUid': '1000',
      'mediaRoot': '/photos/archive',
      'webdavSourceId': 'nas',
      'provider': 'fnnas',
      'enabled': true,
    });
    expect(find.text('AI 相册已启用 · 家庭 NAS'), findsOneWidget);
  });

  testWidgets('AI album waits for a choice when several configurations match', (
    tester,
  ) async {
    final api = await _openAlbum(
      tester,
      candidates: [
        _albumCandidate,
        {..._albumCandidate, 'nasUid': '1001'},
      ],
    );
    await tester.tap(find.text('检测并启用'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('选择相册配置'), findsOneWidget);
    expect(api.calls.where((call) => call.$1 == 'PUT'), isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.calls.where((call) => call.$1 == 'PUT'), isEmpty);

    await tester.tap(find.text('检测并启用'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('家庭 NAS · UID 1001'));
    await tester.pumpAndSettle();
    expect(api.calls.last.$3, containsPair('nasUid', '1001'));
  });

  testWidgets('AI album keeps manual setup available when detection fails', (
    tester,
  ) async {
    final api = await _openAlbum(tester, error: '未找到匹配的 WebDAV 来源');
    await tester.tap(find.text('检测并启用'));
    await tester.pumpAndSettle();
    expect(find.text('未找到匹配的 WebDAV 来源'), findsWidgets);
    expect(api.calls.where((call) => call.$1 == 'PUT'), isEmpty);
    await tester.tap(find.text('高级设置'));
    await tester.pumpAndSettle();
    expect(find.text('飞牛 NAS UID'), findsOneWidget);
  });

  testWidgets('a member cannot open an admin setting from a direct link', (
    tester,
  ) async {
    final api = _SettingsApi('member');
    await tester.pumpWidget(
      MaterialApp(
        home: InstanceSettingsPage(
          api: api,
          initialSection: InstanceSettingSection.album,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('连接地址'), findsOneWidget);
    expect(find.text('管理配置需要实例管理员权限。'), findsOneWidget);
    expect(find.text('AI 相册'), findsNothing);
    expect(api.calls, isEmpty);
  });

  testWidgets('an administrator can save statistics from the direct link', (
    tester,
  ) async {
    final api = _SettingsApi('administrator');
    await tester.pumpWidget(
      MaterialApp(
        home: InstanceSettingsPage(
          api: api,
          initialSection: InstanceSettingSection.statistics,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(api.calls.single, ('GET', '/settings/share-statistics', null));
    final save = find.text('保存统计设置');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();

    final (method, path, body) = api.calls.last;
    expect(method, 'PUT');
    expect(path, '/settings/share-statistics');
    expect(body, {'enabled': true, 'retentionDays': 30});
  });

  testWidgets('WebDAV details show the schedule and can disable the source', (
    tester,
  ) async {
    final nextScan = DateTime(2099, 2, 3, 14, 30);
    final api = _SettingsApi('administrator');
    api.sources.add({
      'id': 'nas',
      'name': '家庭 NAS',
      'baseUrl': 'https://nas.example/files',
      'rootPath': '/相册/归档',
      'username': 'media-test-account',
      'passwordSet': true,
      'enabled': true,
      'previewEnabled': true,
      'scanHours': 6,
      'nextScanAt': nextScan.millisecondsSinceEpoch,
    });
    await tester.pumpWidget(
      MaterialApp(
        home: InstanceSettingsPage(
          api: api,
          initialSection: InstanceSettingSection.webdav,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final sourceName = find.text('家庭 NAS');
    final rootPath = find.textContaining('/相册/归档');
    final username = find.textContaining('media-test-account');
    final actions = find.byWidgetPredicate(
      (widget) => widget is PopupMenuButton && widget.tooltip == '来源操作',
    );
    expect(sourceName, findsOneWidget);
    expect(find.textContaining('已启用'), findsOneWidget);
    expect(rootPath, findsNothing);
    expect(username, findsNothing);
    expect(find.text('下一次扫描时间'), findsNothing);
    expect(actions, findsNothing);
    expect(find.byType(TextField), findsNothing);

    await tester.tap(sourceName);
    await tester.pumpAndSettle();
    expect(rootPath, findsOneWidget);
    expect(username, findsOneWidget);
    expect(find.text('下一次扫描时间'), findsOneWidget);
    final material = MaterialLocalizations.of(tester.element(sourceName));
    final date = material.formatCompactDate(nextScan);
    final time = material.formatTimeOfDay(TimeOfDay.fromDateTime(nextScan));
    expect(find.text('$date $time'), findsOneWidget);

    api.sources.single['nextScanAt'] = 0;
    await tester.drag(find.byType(ListView), const Offset(0, 360));
    await tester.pumpAndSettle();
    expect(find.text('等待扫描'), findsOneWidget);
    expect(find.text('$date $time'), findsNothing);

    await tester.ensureVisible(actions);
    await tester.tap(actions);
    await tester.pumpAndSettle();
    await tester.tap(find.text('停用'));
    await tester.pumpAndSettle();
    expect(api.calls.last.$1, 'PUT');
    expect(api.calls.last.$2, '/integrations/webdav/nas');
    expect(api.calls.last.$3, containsPair('enabled', false));

    expect(find.text('已停用'), findsOneWidget);
    expect(find.text('来源已停用'), findsOneWidget);
    expect(find.text('等待扫描'), findsNothing);
    await tester.ensureVisible(actions);
    await tester.tap(actions);
    await tester.pumpAndSettle();
    expect(find.text('启用'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除 WebDAV 来源？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.calls.any((call) => call.$1 == 'DELETE'), isFalse);
    expect(sourceName, findsOneWidget);
  });

  testWidgets('WebDAV settings show HLS progress and segment counts', (
    tester,
  ) async {
    final api = _SettingsApi('administrator')
      ..sources.add({'id': 'nas', 'name': '家庭 NAS', 'enabled': true})
      ..hlsRecords = [
        {
          'path': 'dav/film.mp4',
          'status': 'processing',
          'phase': 'transcoding',
          'progress': 0.38,
          'segmentCount': 9,
        },
      ];
    await tester.pumpWidget(
      MaterialApp(
        home: InstanceSettingsPage(
          api: api,
          initialSection: InstanceSettingSection.webdav,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('家庭 NAS'));
    await tester.pumpAndSettle();
    final records = find.text('HLS 转码记录');
    await tester.ensureVisible(records);
    await tester.tap(records);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(api.calls.last.$2, '/integrations/webdav-hls/nas');
    expect(find.text('正在生成 HLS 分片 38% · 9 个分片'), findsOneWidget);

    api.hlsRecords = [
      {'path': 'dav/film.mp4', 'status': 'ready', 'segmentCount': 25},
    ];
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('HLS · 25 个分片'), findsNothing);
    await tester.tap(find.text('已完成 · 1'));
    await tester.pumpAndSettle();
    expect(find.text('HLS · 25 个分片'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'DAV/FILM');
    await tester.pumpAndSettle();
    expect(find.text('HLS · 25 个分片'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'missing');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的转码记录。'), findsOneWidget);
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();
    expect(find.text('已完成 · 1'), findsOneWidget);
    expect(find.text('HLS · 25 个分片'), findsNothing);
  });

  testWidgets('WebDAV full scan waits for start and controls the batch', (
    tester,
  ) async {
    final api = _SettingsApi('administrator')
      ..sources.add({'id': 'nas', 'name': '家庭 NAS', 'enabled': true});
    await tester.pumpWidget(
      MaterialApp(
        home: InstanceSettingsPage(
          api: api,
          initialSection: InstanceSettingSection.webdav,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('家庭 NAS'));
    await tester.pumpAndSettle();
    final records = find.text('HLS 转码记录');
    await tester.ensureVisible(records);
    await tester.tap(records);
    await tester.pumpAndSettle();

    await tester.tap(find.text('全量扫描'));
    await tester.pump();
    expect(find.text('正在扫描'), findsOneWidget);
    expect(find.text('开始转码'), findsNothing);
    api.hlsBatch = {
      'id': 'batch',
      'status': 'ready',
      'directories': 9,
      'videos': 53,
      'reused': 10,
      'total': 40,
      'skipped': 3,
    };
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('43 个缺少有效 HLS · 40 个可转换 · 跳过 3 个'), findsOneWidget);
    await tester.tap(find.text('开始转码'));
    await tester.pump();
    expect(find.text('正在转换'), findsOneWidget);
    await tester.tap(find.text('暂停'));
    await tester.pump();
    expect(find.text('暂停中 · 当前视频处理完后暂停'), findsOneWidget);
    await tester.tap(find.text('继续'));
    await tester.pump();
    expect(find.text('正在转换'), findsOneWidget);
    await tester.tap(find.text('暂停'));
    await tester.pump();
    api.hlsBatch = {...api.hlsBatch!, 'status': 'paused', 'succeeded': 1};
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('已处理 1 / 40 · 成功 1 · 失败 0'), findsOneWidget);
    await tester.tap(find.text('继续'));
    await tester.pump();
    await tester.tap(find.text('终止任务'));
    await tester.pumpAndSettle();
    expect(find.text('终止全量任务？'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '终止任务'));
    await tester.pumpAndSettle();
    expect(find.text('已终止'), findsOneWidget);
    final actions = api.calls
        .where((call) => call.$1 == 'POST')
        .map((call) => (call.$3 as Map)['action']);
    expect(actions, [
      'scan',
      'start',
      'pause',
      'resume',
      'pause',
      'resume',
      'cancel',
    ]);
  });

  testWidgets('WebDAV add keeps failed test input and saves advanced options', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 720);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _SettingsApi('administrator')..webDavTestError = '无法连接测试来源';
    await tester.pumpWidget(
      MaterialApp(
        home: InstanceSettingsPage(
          api: api,
          initialSection: InstanceSettingSection.webdav,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('添加来源'));
    await tester.pumpAndSettle();
    expect(find.text('添加 WebDAV 来源'), findsOneWidget);
    Finder field(String label) => find.byWidgetPredicate(
      (widget) => widget is TextField && widget.decoration?.labelText == label,
    );
    final root = field('授权根目录');
    final frequency = find.text('预览扫描频率');
    expect(root, findsNothing);
    expect(frequency, findsNothing);

    await tester.enterText(field('显示名称'), '家庭相册');
    await tester.enterText(field('WebDAV 地址'), 'https://nas.example/dav');
    final testConnection = find.text('测试只读连接');
    await tester.ensureVisible(testConnection);
    await tester.tap(testConnection);
    await tester.pumpAndSettle();
    expect(find.text('无法连接测试来源'), findsOneWidget);
    expect(find.text('家庭相册'), findsOneWidget);
    final (testMethod, testPath, testBody) = api.calls.last;
    expect((testMethod, testPath), ('POST', '/integrations/webdav/test'));
    expect(testBody, {
      'name': '家庭相册',
      'baseUrl': 'https://nas.example/dav',
      'rootPath': '/',
      'username': '',
      'password': '',
      'previewEnabled': false,
      'scanHours': 6,
    });

    final advanced = find.text('更多设置');
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    expect(root, findsOneWidget);
    expect(frequency, findsNothing);
    await tester.ensureVisible(root);
    await tester.enterText(root, '/照片');
    final preview = find.text('生成预览缓存');
    await tester.ensureVisible(preview);
    await tester.tap(preview);
    await tester.pumpAndSettle();
    expect(frequency, findsOneWidget);

    final save = find.text('保存来源');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    final (_, _, body) = api.calls.singleWhere(
      (call) => call.$1 == 'POST' && call.$2 == '/integrations/webdav',
    );
    expect(body, containsPair('rootPath', '/照片'));
    expect(body, containsPair('previewEnabled', true));
    expect(find.text('添加 WebDAV 来源'), findsNothing);
    expect(find.text('家庭相册'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test(
    'sticker upload sends multipart fields and bearer authentication',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final directory = await Directory.systemTemp.createTemp(
        'clara-sticker-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = await File('${directory.path}/image.png')
          .writeAsBytes([0, 13, 42]);
      final api = ClaraApi(
        baseUrl: 'http://127.0.0.1:${server.port}/api/v1',
        token: 'test',
      );
      final received = server.first.then((request) async {
        final body = const Utf8Decoder(allowMalformed: true)
            .convert(await request.expand((chunk) => chunk).toList());
        request.response.statusCode = HttpStatus.created;
        request.response.write('{}');
        await request.response.close();
        return (request, body);
      });

      await HttpOverrides.runWithHttpOverrides(
        () => api.uploadInstanceSticker(
          pack: '家庭',
          name: '点赞',
          alt: '竖起拇指',
          file: file,
        ),
        _LocalHttpOverrides(),
      );

      final (request, body) = await received;
      expect(request.uri.path, '/api/v1/admin/stickers');
      expect(
        request.headers.value(HttpHeaders.authorizationHeader),
        'Bearer test',
      );
      expect(request.headers.contentType?.mimeType, 'multipart/form-data');
      expect(body, contains('name="packName"'));
      expect(body, contains('家庭'));
      expect(body, contains('name="altText"'));
      expect(body, contains('name="file"; filename="sticker.png"'));
      expect(body, contains(String.fromCharCodes([0, 13, 42])));
    },
  );

  test(
    'batch upload pairs repeated metadata with photos in selection order',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final api = ClaraApi(
        baseUrl: 'http://127.0.0.1:${server.port}/api/v1',
        token: 'test',
      );
      final received = server.first.then((request) async {
        final body = utf8.decode(
          await request.expand((chunk) => chunk).toList(),
        );
        final boundary = request.headers.contentType!.parameters['boundary'];
        request.response.statusCode = HttpStatus.created;
        request.response.write('{}');
        await request.response.close();
        return (
          request.uri.path,
          body
              .split('--$boundary')
              .where((part) => part.contains('Content-Disposition'))
              .map((part) => part.split('\r\n\r\n').last.trim())
              .toList(),
        );
      });

      await HttpOverrides.runWithHttpOverrides(
        () => api.uploadInstanceStickerBatch('collection', [
          (
            name: '第一张',
            altText: '举手',
            png: Uint8List.fromList(utf8.encode('image1')),
          ),
          (
            name: '第二张',
            altText: '击掌',
            png: Uint8List.fromList(utf8.encode('image2')),
          ),
        ]),
        _LocalHttpOverrides(),
      );
      final (path, parts) = await received;
      expect(path, '/api/v1/admin/sticker-packs/collection/stickers');
      expect(parts, ['第一张', '举手', '第二张', '击掌', 'image1', 'image2']);
    },
  );

  test(
    'backup download exports streamed bytes and removes its staging file',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final directory = await Directory.systemTemp.createTemp(
        'clara-backup-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final api = ClaraApi(
        baseUrl: 'http://127.0.0.1:${server.port}/api/v1',
        token: 'test',
      );
      final received = server.first.then((request) async {
        request.response.add([31, 139, 8, 0]);
        await request.response.close();
        return request;
      });
      const storage = MethodChannel('clara/storage');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      List<int>? exported;
      String? stagingPath;
      messenger.setMockMethodCallHandler(storage, (call) async {
        return switch (call.method) {
          'pickBackupDestination' => 'content://test/backup',
          'getAppCacheDir' => directory.path,
          'saveBackupFile' => await () async {
            expect(call.arguments['destination'], 'content://test/backup');
            final path = call.arguments['path'] as String;
            stagingPath = path;
            exported = await File(path).readAsBytes();
          }(),
          _ => throw StateError('Unexpected call ${call.method}'),
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(storage, null));

      final saved = await HttpOverrides.runWithHttpOverrides(
        () => api.downloadInstanceBackup('test', 'clara.tar.gz'),
        _LocalHttpOverrides(),
      );
      expect(saved, isTrue);
      final request = await received;
      expect(request.uri.path, '/api/v1/admin/backups/test/download');
      expect(
        request.headers.value(HttpHeaders.authorizationHeader),
        'Bearer test',
      );
      expect(exported, [31, 139, 8, 0]);
      expect(await File(stagingPath!).exists(), isFalse);
    },
  );
}
