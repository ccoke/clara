import 'dart:io';

import 'package:clara_app/api.dart';
import 'package:clara_app/main.dart';
import 'package:clara_app/offline_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _summary = '学会了自己扶着站起来';
const _detail = '全家都很开心';

class _MilestoneApi extends ClaraApi {
  _MilestoneApi() : super(baseUrl: 'http://127.0.0.1:1/api/v1');

  final requests = <({int offset, bool milestones})>[];

  final milestone = CapsuleItem(
    id: 'milestone',
    timelineId: 'family',
    title: '时间胶囊',
    body: '$_summary！$_detail。',
    eventDate: DateTime(2026, 10, 15),
    milestone: true,
  );

  @override
  Future<List<Timeline>> timelines() async => [
    Timeline.fromJson({'id': 'family', 'name': '家庭', 'role': 'owner'}),
  ];

  @override
  Future<List<Map<String, dynamic>>> notifications() async => [];

  @override
  Future<List<Map<String, dynamic>>> comments(String capsuleId) async => [];

  @override
  Future<Map<String, dynamic>> cachedCapsuleChanges(
    String timelineId,
    int since, {
    required bool metadataOnly,
  }) async => {'cursor': 0, 'latestCursor': 0, 'items': []};

  @override
  Future<CapsulePage> capsulePage(
    String timelineId, {
    int offset = 0,
    bool milestones = false,
  }) async {
    expect(timelineId, 'family');
    requests.add((offset: offset, milestones: milestones));
    if (milestones) {
      return CapsulePage(items: [milestone], total: 1, milestoneTotal: 1);
    }
    return CapsulePage(
      items: offset == 0
          ? [
              for (var index = 0; index < 24; index++)
                CapsuleItem(
                  id: 'daily-$index',
                  timelineId: 'family',
                  title: '日常记录 $index',
                  body: '',
                  eventDate: DateTime(2026, 11, 30 - index),
                  milestone: false,
                ),
            ]
          : [milestone],
      total: 25,
      milestoneTotal: 1,
      nextOffset: offset == 0 ? 24 : null,
    );
  }
}

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (finder.evaluate().isEmpty && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(finder, findsOneWidget);
}

void main() {
  testWidgets('milestone filter loads its own rows and preserves navigation', (
    tester,
  ) async {
    const channel = MethodChannel('clara/storage');
    final root = Directory.systemTemp.createTempSync('clara-milestone-filter-');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      root.deleteSync(recursive: true);
    });

    final api = _MilestoneApi();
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
      await _waitFor(tester, find.text('日常记录 0'));
      expect(api.requests, [(offset: 0, milestones: false)]);

      final scrollable = find.byType(Scrollable).first;
      double offset() =>
          tester.state<ScrollableState>(scrollable).position.pixels;
      await tester.drag(scrollable, const Offset(0, -450));
      await tester.pumpAndSettle();
      final originalOffset = offset();
      expect(originalOffset, greaterThan(0));

      final milestones = find.textContaining(RegExp(r'^里程碑')).hitTestable();
      expect(milestones, findsOneWidget);
      await tester.tap(milestones);
      final summary = find.textContaining(_summary);
      await _waitFor(tester, summary);
      Set<bool> activeFilter() => tester
          .widget<SegmentedButton<bool>>(find.byType(SegmentedButton<bool>))
          .selected;
      expect(activeFilter(), {true});
      expect(api.requests, [
        (offset: 0, milestones: false),
        (offset: 0, milestones: true),
      ]);
      expect(
        find.textContaining(RegExp(r'^2026\s*年\s*10\s*月$')),
        findsOneWidget,
      );
      expect(find.text('时间胶囊'), findsNothing);
      expect(find.textContaining(_detail), findsNothing);
      expect(find.textContaining('日常记录'), findsNothing);

      await tester.ensureVisible(summary);
      await tester.tap(summary);
      await tester.pumpAndSettle();
      expect(find.text('胶囊详情'), findsOneWidget);
      expect(find.textContaining(_detail), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(summary, findsOneWidget);
      expect(find.textContaining('日常记录'), findsNothing);
      expect(activeFilter(), {true});

      final all = find.textContaining(RegExp(r'^全部胶囊')).hitTestable();
      await tester.tap(all);
      await tester.pumpAndSettle();
      expect(find.textContaining('日常记录'), findsWidgets);
      expect(activeFilter(), {false});
      expect(offset(), closeTo(originalOffset, 1));
      expect(api.requests.where((request) => request.milestones), hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
