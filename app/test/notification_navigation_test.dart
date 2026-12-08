import 'dart:async';
import 'dart:io';

import 'package:clara_app/api.dart';
import 'package:clara_app/main.dart';
import 'package:clara_app/offline_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _NotificationApi extends ClaraApi {
  _NotificationApi() : super(baseUrl: 'http://127.0.0.1:1/api/v1');

  final requested = <String>[];
  final readRequest = Completer<void>();

  @override
  Future<List<Timeline>> timelines() async => [];

  @override
  Future<List<Map<String, dynamic>>> notifications() async => [
    for (final kind in [
      'comment',
      'like',
      'comment_mention',
      'comment_reply',
      'new_capsule',
      'deleted',
    ])
      {
        'id': 'notification-$kind',
        'kind': kind,
        'body': '消息 $kind',
        'entityType': 'capsule',
        'entityId': 'capsule-$kind',
        'timelineId': 'other-timeline',
        'read': kind != 'comment',
      },
  ];

  @override
  Future<void> markNotificationRead(String id) {
    expect(id, 'notification-comment');
    return readRequest.future;
  }

  @override
  Future<CapsuleItem> capsule(String capsuleId) async {
    requested.add(capsuleId);
    return CapsuleItem.fromJson({
      'id': capsuleId,
      'timelineId': 'other-timeline',
      'title': '目标 $capsuleId',
      'body': '胶囊内容',
      'deleted': capsuleId == 'capsule-deleted',
    });
  }

  @override
  Future<List<Map<String, dynamic>>> comments(String capsuleId) async => [];
}

void main() {
  testWidgets(
    'opens each referenced capsule without waiting for read receipt',
    (tester) async {
      const channel = MethodChannel('clara/storage');
      final root = Directory.systemTemp.createTempSync('clara-notifications-');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => root.path);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        root.deleteSync(recursive: true);
      });
      final api = _NotificationApi();
      final store = (await tester.runAsync(
        () => OfflineStore.open(
          server: api.baseUrl,
          instanceId: 'instance',
          userId: 'user',
          historyGeneration: 1,
          permissionRevision: 1,
        ),
      ))!;
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: HomePage(
              api: api,
              user: const {'id': 'user'},
              offlineStore: store,
            ),
          ),
        );
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (find.byType(CircularProgressIndicator).evaluate().isNotEmpty &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
      });
      await tester.tap(find.text('消息'));
      await tester.pumpAndSettle();

      for (final kind in [
        'comment',
        'like',
        'comment_mention',
        'comment_reply',
        'new_capsule',
      ]) {
        final tile = find.text('消息 $kind');
        await tester.scrollUntilVisible(
          tile,
          140,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(tile);
        await tester.pumpAndSettle();
        expect(api.requested.last, 'capsule-$kind');
        expect(find.text('胶囊详情'), findsOneWidget);
        expect(find.text('目标 capsule-$kind'), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
      }
      final deleted = find.text('消息 deleted');
      await tester.scrollUntilVisible(
        deleted,
        140,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(deleted);
      await tester.pumpAndSettle();
      expect(find.text('胶囊已移到回收站。'), findsOneWidget);
      expect(find.text('胶囊详情'), findsNothing);
      api.readRequest.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}
