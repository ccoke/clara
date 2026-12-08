import 'dart:io';

import 'package:clara_app/api.dart';
import 'package:clara_app/main.dart';
import 'package:clara_app/offline_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _PagedCapsuleApi extends ClaraApi {
  _PagedCapsuleApi() : super(baseUrl: 'http://127.0.0.1:1/api/v1');

  final requests = <int>[];
  final metadataRequests = <bool>[];
  bool failNext = true;
  bool offline = false;

  @override
  Future<List<Timeline>> timelines() async {
    if (offline) throw const SocketException('offline');
    return [
      Timeline.fromJson({'id': 'family', 'name': '家庭', 'role': 'owner'}),
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> notifications() async => [];

  @override
  Future<Map<String, dynamic>> cachedCapsuleChanges(
    String timelineId,
    int since, {
    required bool metadataOnly,
  }) async {
    metadataRequests.add(metadataOnly);
    return {'cursor': 3, 'latestCursor': 3, 'items': []};
  }

  @override
  Future<CapsulePage> capsulePage(
    String timelineId, {
    int offset = 0,
    bool milestones = false,
  }) async {
    expect(timelineId, 'family');
    requests.add(offset);
    if (offset == 24 && failNext) {
      failNext = false;
      throw const SocketException('offline');
    }
    return CapsulePage(
      total: 25,
      milestoneTotal: 1,
      nextOffset: offset == 0 ? 24 : null,
      items: [
        for (var index = offset; index < (offset == 0 ? 24 : 25); index++)
          CapsuleItem(
            id: 'capsule-$index',
            timelineId: timelineId,
            title: '胶囊 $index',
            body: '',
            eventDate: DateTime(2026, 12, 1).subtract(Duration(days: index)),
            milestone: index == 24,
          ),
      ],
    );
  }
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() complete) async {
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  while (!complete() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(complete(), isTrue);
}

void main() {
  testWidgets(
    'fetches pages near the end, keeps loaded rows on failure and caches both pages',
    (tester) async {
      const channel = MethodChannel('clara/storage');
      final root = Directory.systemTemp.createTempSync('clara-capsule-pages-');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => root.path,
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        root.deleteSync(recursive: true);
      });
      final api = _PagedCapsuleApi();
      final store = (await tester.runAsync(
        () => OfflineStore.open(
          server: api.baseUrl,
          instanceId: 'instance',
          userId: 'user',
          historyGeneration: 1,
          permissionRevision: 1,
        ),
      ))!;
      Widget app(Key key) => MaterialApp(
        home: HomePage(
          key: key,
          api: api,
          user: const {'id': 'user'},
          offlineStore: store,
        ),
      );

      await tester.runAsync(() async {
        await tester.pumpWidget(app(const ValueKey('online')));
        await _pumpUntil(tester, () => find.text('胶囊 0').evaluate().isNotEmpty);
        expect(api.requests, [0]);
        expect(api.metadataRequests, [true]);
        expect(find.text('全部胶囊 25'), findsOneWidget);
        expect(find.text('里程碑 1'), findsOneWidget);
        expect(find.text('胶囊 24'), findsNothing);
        expect((await store.capsules('family')).length, 24);
      });
      await tester.runAsync(() async {
        await tester.scrollUntilVisible(
          find.text('加载失败，点击重试'),
          400,
          scrollable: find.byType(Scrollable).first,
        );
        expect(api.requests, [0, 24]);
        expect((await store.capsules('family')).length, 24);
        await tester.ensureVisible(find.text('加载失败，点击重试'));
        await tester.tap(find.text('加载失败，点击重试'));
        await _pumpUntil(tester, () => (api.requests.length == 3));
        await _pumpUntil(
          tester,
          () =>
              find.text('加载失败，点击重试').evaluate().isEmpty &&
              !(find.bySemanticsLabel('正在加载更多胶囊').evaluate().isNotEmpty),
        );
        expect(api.requests, [0, 24, 24]);
        expect((await store.capsules('family')).length, 25);
        await tester.scrollUntilVisible(
          find.text('胶囊 24'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
      });
      api.offline = true;
      await tester.runAsync(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(app(const ValueKey('offline')));
        await _pumpUntil(
          tester,
          () => find.text('离线工作区').evaluate().isNotEmpty,
        );
        expect(find.text('全部胶囊 25'), findsOneWidget);
        expect(find.text('里程碑 1'), findsOneWidget);
        expect(api.requests, [0, 24, 24]);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );
}
