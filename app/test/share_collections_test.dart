import 'package:clara_app/api.dart';
import 'package:clara_app/capsule_gallery.dart';
import 'package:clara_app/share_collections.dart';
import 'package:clara_app/share_models.dart';
import 'package:clara_app/share_media.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _trip = ShareCapsule(
  id: 'trip',
  title: '第一次出游',
  timelineId: 'family',
  timelineName: '一家人',
  mediaIds: ['photo-1', 'video-1'],
);
const _dinner = ShareCapsule(
  id: 'dinner',
  title: '生日晚饭',
  timelineId: 'family',
  timelineName: '一家人',
);
const _first = ShareCapsule(
  id: 'first',
  title: '入园第一天',
  timelineId: 'school',
  timelineName: '成长记录',
);

ShareCollection _collection(
  String id,
  String name,
  List<ShareCapsule> capsules, {
  ShareStatus status = ShareStatus.active,
  Map<String, List<String>> mediaSelections = const {},
}) => ShareCollection(
  id: id,
  name: name,
  status: status,
  url: Uri.parse('http://192.168.0.1/s/$id'),
  originScope: 'lan',
  sourceTimelineNames: capsules
      .map((item) => item.timelineName)
      .toSet()
      .toList(),
  capsuleCount: capsules.length,
  capsules: capsules,
  mediaSelections: mediaSelections,
  capsuleIds: capsules.map((item) => item.id).toSet(),
);

class _ShareApi extends ClaraApi {
  _ShareApi() : super(baseUrl: 'http://127.0.0.1:1/api/v1');

  final _items = [
    _collection('a', '旅行合集', [_trip]),
    _collection('b', '家庭选集', [_dinner]),
    _collection('c', '去年合集', [_trip], status: ShareStatus.expired),
    _collection('d', '撤销记录', [_first], status: ShareStatus.revoked),
  ];

  String? changedId;
  List<String>? added;
  List<String>? removed;
  Map<String, List<String>>? savedMedia;
  int? savedDays;
  bool? savedGeneratePassword;
  int visitorLikes = 2;

  List<SharedCapsuleMedia> liveShares = const [];
  List<ShareCapsule> eligible = [_trip, _dinner, _first];

  @override
  Future<CapsuleItem> capsule(String capsuleId) async => CapsuleItem(
    id: capsuleId,
    timelineId: 'family',
    title: '时间胶囊',
    body: '在海边散步',
    eventDate: null,
    milestone: false,
    location: const CapsuleLocation('海边'),
    mediaIds: const ['photo-1', 'video-1'],
  );

  @override
  Future<List<SharedCapsuleMedia>> capsuleSharedMedia(String capsuleId) async =>
      liveShares;

  @override
  Future<String> mediaContentType(String mediaId) async => 'video/mp4';

  @override
  Future<ShareCollection> createShare({
    required String name,
    required List<String> capsuleIds,
    int expiresInDays = 30,
    bool generatePassword = false,
    Map<String, List<String>>? mediaSelections,
  }) async {
    savedMedia = mediaSelections;
    savedDays = expiresInDays;
    savedGeneratePassword = generatePassword;
    return _collection(
      'new',
      name,
      (await eligibleShareCapsules())
          .where((item) => capsuleIds.contains(item.id))
          .toList(),
    );
  }

  @override
  Future<({bool permanent, bool generatePassword})> shareLinkOptions() async =>
      (permanent: true, generatePassword: true);

  @override
  Future<List<ShareCollection>> shares() async => List.of(_items);

  @override
  Future<List<ShareCapsule>> eligibleShareCapsules() async => eligible;

  @override
  Future<ShareCollection> share(String shareId) async =>
      _items.firstWhere((item) => item.id == shareId);

  @override
  Future<Map<String, dynamic>> shareStatistics(
    String shareId, {
    int days = 30,
  }) async => {
    'total': 7,
    'uniqueVisitors': 3,
    'periodTotal': 7,
    'periodUniqueVisitors': 3,
    'likes': visitorLikes,
    'legacyViewsWithoutVisitor': true,
    'rangeDays': days,
    'days': [
      {'day': '2026-12-03', 'views': 7, 'uniqueVisitors': 3},
    ],
  };

  @override
  Future<ShareCollection> updateShare(
    String shareId, {
    String? name,
    List<String> addCapsuleIds = const [],
    List<String> removeCapsuleIds = const [],
    Map<String, List<String>>? mediaSelections,
  }) async {
    changedId = shareId;
    added = addCapsuleIds;
    removed = removeCapsuleIds;
    savedMedia = mediaSelections;
    final original = await share(shareId);
    final picked = original.capsuleIds
        .union(addCapsuleIds.toSet())
        .difference(removeCapsuleIds.toSet());
    final items = await eligibleShareCapsules();
    final updated = _collection(
      shareId,
      name ?? original.name,
      items.where((item) => picked.contains(item.id)).toList(),
      mediaSelections: {...original.mediaSelections, ...?mediaSelections},
    );
    _items[_items.indexOf(original)] = updated;
    return updated;
  }
}

void main() {
  const tripCapsule = CapsuleItem(
    id: 'trip',
    timelineId: 'family',
    title: '第一次出游',
    body: '周末出发',
    eventDate: null,
    milestone: false,
    mediaIds: ['photo-1', 'video-1'],
  );

  testWidgets('defaults to the active collection sharing this capsule', (
    tester,
  ) async {
    final api = _ShareApi();
    final matching = api._items.removeAt(0);
    api._items.insert(
      2,
      _collection(
        matching.id,
        matching.name,
        [_trip],
        mediaSelections: {
          'trip': ['video-1'],
        },
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: ShareComposer(api: api, capsule: tripCapsule),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('1 个胶囊 · 1 项素材'), findsOneWidget);
    expect(find.text('创建分享链接'), findsNothing);
    final join = find.text('加入合集');
    final button = find.ancestor(
      of: join,
      matching: find.byWidgetPredicate((widget) => widget is FilledButton),
    );
    expect(tester.widget<FilledButton>(button).onPressed, isNull);
    expect(api.changedId, isNull);

    await tester.ensureVisible(find.text('清空'));
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    await tester.tap(join);
    await tester.pumpAndSettle();

    expect(api.changedId, matching.id);
    expect(api.added, isEmpty);
    expect(api.savedMedia, {'trip': <String>[]});
  });

  testWidgets('defaults an unshared capsule to a collection on its timeline', (
    tester,
  ) async {
    final api = _ShareApi()
      .._items.insert(0, _collection('school', '学校合集', [_first]))
      ..eligible.add(
        const ShareCapsule(
          id: 'new',
          title: '新胶囊',
          timelineId: 'family',
          timelineName: '一家人',
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: ShareComposer(
          api: api,
          capsule: const CapsuleItem(
            id: 'new',
            timelineId: 'family',
            title: '新胶囊',
            body: '',
            eventDate: null,
            milestone: false,
            mediaIds: [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('旅行合集'), findsOneWidget);
    expect(api.changedId, isNull);
    await tester.tap(find.text('加入合集'));
    await tester.pumpAndSettle();
    expect(api.changedId, 'a');
    expect(api.added, ['new']);
  });

  testWidgets(
    'shares only selected entries into the explicitly named collection',
    (tester) async {
      final api = _ShareApi();
      await tester.pumpWidget(
        MaterialApp(
          home: ShareComposer(
            api: api,
            timeline: const Timeline(id: 'family', name: '一家人'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(CheckboxListTile), findsNothing);
      await tester.tap(find.text('全部 2 个胶囊'));
      await tester.pumpAndSettle();
      final scrollable = find.byType(CustomScrollView);
      await tester.drag(scrollable, const Offset(0, -370));
      await tester.pumpAndSettle();

      final trip = find.widgetWithText(CheckboxListTile, _trip.title);
      final dinner = find.widgetWithText(CheckboxListTile, _dinner.title);
      expect(tester.widget<CheckboxListTile>(trip).value, isTrue);
      expect(tester.widget<CheckboxListTile>(dinner).value, isTrue);
      expect(find.text(_first.title), findsNothing);

      await tester.tap(dinner);
      await tester.drag(scrollable, const Offset(0, 500));
      await tester.pumpAndSettle();
      await tester.tap(find.text('旅行合集'));
      await tester.pumpAndSettle();
      expect(find.text('去年合集'), findsNothing);

      await tester.tap(find.text('家庭选集'));
      await tester.pumpAndSettle();
      expect(find.text('保存后，原链接会立即显示更新后的内容。'), findsOneWidget);
      await tester.tap(find.text('加入合集'));
      await tester.pumpAndSettle();

      expect(api.changedId, 'b');
      expect(api.added, ['trip']);
      expect(find.text('分享合集'), findsOneWidget);
      expect(find.text('家庭选集'), findsOneWidget);
    },
  );

  testWidgets('an explicit empty selection creates a text-only share', (
    tester,
  ) async {
    final api = _ShareApi();
    await tester.pumpWidget(
      MaterialApp(
        home: ShareComposer(api: api, capsule: tripCapsule),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -500));
    await tester.pumpAndSettle();
    final destination = find.widgetWithText(ListTile, '旅行合集').last;
    await tester.ensureVisible(destination);
    await tester.tap(destination);
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建合集'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('清空'));
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.text('1 个胶囊 · 0 项素材'), findsOneWidget);
    expect(find.text('仅分享胶囊文字和地点（如有）'), findsOneWidget);
    await tester.tap(find.text('创建分享链接'));
    await tester.pumpAndSettle();
    expect(api.savedMedia, {'trip': <String>[]});
  });

  testWidgets('selects a subset of attachments from a timeline', (
    tester,
  ) async {
    final api = _ShareApi().._items.clear();
    await tester.pumpWidget(
      MaterialApp(
        home: ShareComposer(
          api: api,
          timeline: const Timeline(id: 'family', name: '一家人'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部 2 个胶囊'));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -370));
    await tester.pumpAndSettle();
    await tester.tap(find.text('素材 2/2'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('取消选择素材 1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('完成 · 已选 1/2'));
    await tester.pumpAndSettle();
    expect(find.text('素材 1/2'), findsOneWidget);
    await tester.tap(find.text('创建分享链接'));
    await tester.pumpAndSettle();
    expect(api.savedMedia, {
      'trip': ['video-1'],
      'dinner': <String>[],
    });
  });

  testWidgets('creates a permanent link with a generated password', (
    tester,
  ) async {
    final api = _ShareApi().._items.clear();
    await tester.pumpWidget(
      MaterialApp(
        home: ShareComposer(
          api: api,
          timeline: const Timeline(id: 'family', name: '一家人'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('30 天'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('永久').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('生成随机密码'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建分享链接'));
    await tester.pumpAndSettle();
    expect(api.savedDays, 0);
    expect(api.savedGeneratePassword, isTrue);
    expect(api.savedMedia?.keys, containsAll(['trip', 'dinner']));
  });

  testWidgets('filters and deselects a date in a timeline with 142 capsules', (
    tester,
  ) async {
    final api = _ShareApi()
      .._items.clear()
      ..eligible = List.generate(
        142,
        (index) => ShareCapsule(
          id: 'family-$index',
          title: '时间胶囊',
          timelineId: 'family',
          timelineName: '一家人',
          eventDate: DateTime(2026, 12, 1).subtract(Duration(days: index)),
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: ShareComposer(
          api: api,
          timeline: const Timeline(id: 'family', name: '一家人'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.text('创建分享链接').hitTestable(), findsOneWidget);
    await tester.tap(find.text('全部 142 个胶囊'));
    await tester.pumpAndSettle();

    final search = find.byType(TextFormField);
    await tester.scrollUntilVisible(
      search,
      120,
      scrollable: find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.enterText(search, '2026-12-01');
    await tester.pumpAndSettle();
    final deselect = find.text('取消选择结果');
    await tester.ensureVisible(deselect);
    await tester.tap(deselect);
    await tester.pumpAndSettle();

    expect(find.text('141 个胶囊 · 0 项素材'), findsOneWidget);
    await tester.tap(find.text('创建分享链接'));
    await tester.pumpAndSettle();
    expect(api.savedMedia, hasLength(141));
    expect(api.savedMedia?.containsKey('family-0'), isFalse);
  });

  testWidgets('browses a large share and previews only its selected media', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 760);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final api = _ShareApi();
    final capsules = List.generate(
      142,
      (index) => ShareCapsule(
        id: 'family-$index',
        title: index == 141 ? '找到旧胶囊' : '时间胶囊',
        timelineId: 'family',
        timelineName: '一家人',
        eventDate: DateTime(2026, 12, 1).subtract(Duration(days: index)),
        mediaIds: const ['photo-1', 'video-1'],
      ),
    );
    final item = _collection(
      'large',
      '家庭合集',
      capsules,
      mediaSelections: {
        'family-0': [],
        'family-141': ['video-1'],
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: ShareDetailPage(api: api, collectionId: item.id, initial: item),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('142 个胶囊 · 281 项素材'), findsOneWidget);
    expect(find.textContaining('仅文字和地点', skipOffstage: false), findsOneWidget);
    expect(find.text('找到旧胶囊', skipOffstage: false), findsNothing);
    expect(find.byType(ShareMediaCover).evaluate().length, lessThan(12));

    await tester.enterText(find.byType(TextField), '2026-07-13');
    await tester.pumpAndSettle();
    expect(find.text('找到 1 个胶囊'), findsOneWidget);
    expect(
      tester.widget<ShareMediaCover>(find.byType(ShareMediaCover)).mediaId,
      'video-1',
    );
    await tester.tap(find.text('找到旧胶囊'));
    await tester.pumpAndSettle();
    expect(find.text('在海边散步'), findsOneWidget);
    expect(find.text('地点 · 海边'), findsOneWidget);
    expect(
      tester.widget<CapsuleGallery>(find.byType(CapsuleGallery)).mediaIds,
      ['video-1'],
    );
  });

  testWidgets('only marks assets contained in a current share', (tester) async {
    final api = _ShareApi()
      ..liveShares = [
        const SharedCapsuleMedia(
          id: 'a',
          name: '旅行合集',
          mediaIds: {'video-1'},
          canManage: true,
        ),
      ];
    final refresh = ValueNotifier(0);
    addTearDown(refresh.dispose);
    String? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CapsuleSharedMediaGallery(
            api: api,
            capsule: const CapsuleItem(
              id: 'trip',
              timelineId: 'family',
              title: '第一次出游',
              body: '',
              eventDate: null,
              milestone: false,
              mediaIds: ['photo-1', 'video-1'],
            ),
            cacheScope: null,
            refresh: refresh,
            openCollection: (id) async => opened = id,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('正在分享'), findsOneWidget);
    await tester.tap(find.text('1 项正在分享'));
    await tester.pumpAndSettle();
    expect(find.text('素材 2'), findsOneWidget);
    await tester.tap(find.text('旅行合集'));
    await tester.pumpAndSettle();
    expect(opened, 'a');
    api.liveShares = [];
    refresh.value++;
    await tester.pumpAndSettle();
    expect(find.byTooltip('正在分享'), findsNothing);
  });

  testWidgets('edits collection contents across timelines', (tester) async {
    final api = _ShareApi();
    await tester.pumpWidget(MaterialApp(home: ShareCollectionsPage(api: api)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旅行合集'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑分享内容'));
    await tester.pumpAndSettle();

    final checkedBefore = find.widgetWithText(CheckboxListTile, _trip.title);
    final otherTimeline = find.widgetWithText(CheckboxListTile, _first.title);
    expect(tester.widget<CheckboxListTile>(checkedBefore).value, isTrue);
    expect(tester.widget<CheckboxListTile>(otherTimeline).value, isFalse);
    await tester.tap(checkedBefore);
    await tester.tap(otherTimeline);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存分享内容'));
    await tester.pumpAndSettle();

    expect(api.changedId, 'a');
    expect(api.added, [_first.id]);
    expect(api.removed, [_trip.id]);
    expect(find.text(_first.title), findsOneWidget);
    expect(find.text(_trip.title), findsNothing);
  });

  testWidgets('share statistics show distinct visitors and guest likes', (
    tester,
  ) async {
    final api = _ShareApi();
    await tester.pumpWidget(MaterialApp(home: ShareCollectionsPage(api: api)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旅行合集'));
    await tester.pumpAndSettle();
    final stats = find.text('访客统计');
    await tester.tap(find.byTooltip('合集操作'));
    await tester.pumpAndSettle();
    await tester.tap(stats);
    await tester.pumpAndSettle();

    expect(find.text('累计 7 次访问 · 3 位访客'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '访客点赞'), findsOneWidget);
    expect(find.text('2 个'), findsOneWidget);
    expect(find.text('访客人数从启用去重统计时开始计算。'), findsOneWidget);

    api.visitorLikes = 3;
    await tester.tap(find.byTooltip('刷新'));
    await tester.pumpAndSettle();
    expect(find.text('3 个'), findsOneWidget);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    api.visitorLikes = 4;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('4 个'), findsOneWidget);
  });

  testWidgets('filters share statuses and opens the displayed guest address', (
    tester,
  ) async {
    const channel = MethodChannel('clara/sharing');
    MethodCall? opened;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      opened = call;
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(home: ShareCollectionsPage(api: _ShareApi())),
    );
    await tester.pumpAndSettle();

    expect(find.text('旅行合集'), findsOneWidget);
    expect(find.text('撤销记录'), findsNothing);
    await tester.tap(find.text('已撤销'));
    await tester.pumpAndSettle();
    expect(find.text('撤销记录'), findsOneWidget);
    expect(find.text('旅行合集'), findsNothing);
    await tester.tap(find.text('生效中'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('旅行合集'));
    await tester.pumpAndSettle();
    expect(find.text('仅局域网可访问。'), findsOneWidget);
    await tester.tap(find.text('预览访客页'));
    await tester.pumpAndSettle();
    expect(opened?.method, 'openGuestLink');
    expect(opened?.arguments, 'http://192.168.0.1/s/a?preview=1');
  });
}
