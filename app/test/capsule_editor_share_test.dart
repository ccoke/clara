import 'dart:io';

import 'package:clara_app/api.dart';
import 'package:clara_app/main.dart';
import 'package:clara_app/offline_store.dart';
import 'package:clara_app/share_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _EditorApi extends ClaraApi {
  _EditorApi() : super(baseUrl: 'http://127.0.0.1:1');

  final saved = <String, CapsuleItem>{
    'existing': CapsuleItem.fromJson({
      'id': 'existing',
      'timelineId': 'family',
      'title': '以前的胶囊',
      'eventDate': '2026-10-10',
      'authorId': 'user',
      'version': 1,
    }),
  };
  final shared = <String>{};
  final events = <String>[];
  final applied = <String>{};

  @override
  Future<List<Timeline>> timelines() async => const [
    Timeline(id: 'family', name: '家庭', role: 'owner'),
  ];

  @override
  Future<List<Map<String, dynamic>>> notifications() async => [];

  @override
  Future<List<Map<String, dynamic>>> comments(String capsuleId) async => [];

  @override
  Future<List<SharedCapsuleMedia>> capsuleSharedMedia(String capsuleId) async =>
      [];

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
  }) async => CapsulePage(
    items: saved.values.toList(),
    total: saved.length,
    milestoneTotal: 0,
  );

  ShareCollection get _collection => ShareCollection(
    id: 'album',
    name: '给家人看的合集',
    status: ShareStatus.active,
    capsuleIds: shared.toSet(),
  );

  @override
  Future<List<ShareCollection>> shares() async => [
    _collection,
    const ShareCollection(
      id: 'expired',
      name: '过期合集',
      status: ShareStatus.expired,
    ),
  ];

  @override
  Future<ShareCollection> share(String shareId) async => _collection;

  @override
  Future<Map<String, dynamic>> applySyncOperation(
    Map<String, dynamic> operation,
  ) async {
    if (!applied.add(operation['operationId'] as String)) return {};
    final capsule = CapsuleItem.fromJson({
      ...Map<String, dynamic>.from(operation['capsule'] as Map),
      'authorId': 'user',
      'version': 2,
    });
    events.add('save:${capsule.id}');
    saved[capsule.id] = capsule;
    return {};
  }

  @override
  Future<ShareCollection> updateShare(
    String shareId, {
    String? name,
    List<String> addCapsuleIds = const [],
    List<String> removeCapsuleIds = const [],
    Map<String, List<String>>? mediaSelections,
  }) async {
    expect(shareId, 'album');
    final id = addCapsuleIds.single;
    expect(saved, contains(id));
    expect(mediaSelections, {id: saved[id]!.mediaIds});
    events.add('share:$id');
    shared.add(id);
    return _collection;
  }
}

Future<void> _waitFor(WidgetTester tester, bool Function() ready) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!ready() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), isTrue);
}

void main() {
  testWidgets(
    'create and edit save before sharing, with a calendar-only date',
    (tester) async {
      const storage = MethodChannel('clara/storage');
      final root = Directory.systemTemp.createTempSync('clara-editor-share-');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(storage, (_) async => root.path);
      addTearDown(() {
        messenger.setMockMethodCallHandler(storage, null);
        root.deleteSync(recursive: true);
      });

      final api = _EditorApi();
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
        Future<void> finishTransition() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
        }

        final original = find.text('以前的胶囊');
        await _waitFor(tester, () => original.evaluate().isNotEmpty);
        await tester.tap(original);
        await finishTransition();
        await tester.tap(find.byTooltip('编辑胶囊'));
        await finishTransition();

        final date = find.text('发生日期');
        await tester.ensureVisible(date);
        await tester.tap(date);
        await finishTransition();
        final dateDialog = find.byType(DatePickerDialog);
        expect(
          tester.widget<DatePickerDialog>(dateDialog).initialEntryMode,
          DatePickerEntryMode.calendarOnly,
        );
        expect(
          find.descendant(of: dateDialog, matching: find.byType(TextField)),
          findsNothing,
        );
        await tester.tap(find.text('确认日期'));
        await finishTransition();

        Future<void> chooseCollection() async {
          final dialog = find.byType(AlertDialog);
          final destination = find.widgetWithText(ListTile, '加入分享合集');
          await tester.ensureVisible(destination);
          await tester.tap(destination);
          final collection = find
              .descendant(of: dialog, matching: find.text('给家人看的合集'))
              .hitTestable();
          await _waitFor(tester, () => collection.evaluate().isNotEmpty);
          await finishTransition();
          expect(collection, findsOneWidget);
          expect(find.text('过期合集'), findsNothing);
          await tester.tap(collection);
          await finishTransition();
          expect(dialog, findsNothing);
          expect(
            find.descendant(of: destination, matching: find.text('给家人看的合集')),
            findsOneWidget,
          );
        }

        await chooseCollection();
        expect(api.events, isEmpty);
        await tester.tap(find.widgetWithText(FilledButton, '保存'));
        await _waitFor(tester, () => api.events.length == 2);
        await _waitFor(tester, () => store.pendingOperations.isEmpty);
        expect(api.events, ['save:existing', 'share:existing']);
        await finishTransition();
        await tester.pageBack();
        await finishTransition();

        await tester.tap(find.bySemanticsLabel('记录一个胶囊'));
        await finishTransition();
        await tester.enterText(find.byType(TextField).first, '新的胶囊');
        await chooseCollection();
        expect(api.events, hasLength(2));
        final publish = find.widgetWithText(FilledButton, '发布胶囊');
        expect(tester.widget<FilledButton>(publish).onPressed, isNotNull);
        await tester.tap(publish);
        await finishTransition();
        expect(publish, findsNothing);
        await _waitFor(tester, () => api.events.length >= 4);
        await _waitFor(tester, () => store.pendingOperations.isEmpty);
        final newId = api.saved.keys.singleWhere((id) => id != 'existing');
        expect(api.events, [
          'save:existing',
          'share:existing',
          'save:$newId',
          'share:$newId',
        ]);
        await _waitFor(tester, () => find.text('新的胶囊').evaluate().isNotEmpty);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    },
  );
}
