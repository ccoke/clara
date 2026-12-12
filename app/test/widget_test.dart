import 'dart:io';

import 'package:clara_app/main.dart';
import 'package:clara_app/api.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:slider_captcha/slider_captcha.dart';

class _SliderCoordinateProvider extends SliderCaptchaClientProvider {
  _SliderCoordinateProvider()
    : super(
        puzzleBase64: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
        pieceBase64: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
        coordinatesY: 53 / 155,
      );

  @override
  Future<bool> init(BuildContext context) async {
    puzzleSize = const Size(280, 155);
    pieceSize = const Size(48, 48);
    ratio = puzzleSize.width / MediaQuery.sizeOf(context).width;
    puzzleImage = null;
    pieceImage = null;
    return true;
  }
}

void main() {
  test('instance URLs accept HTTP and HTTPS', () {
    expect(
      ClaraApi(baseUrl: 'http://localhost.example.test/api/v1').baseUrl,
      'http://localhost.example.test/api/v1',
    );
    for (final address in ['https://user@example.test/api/v1']) {
      expect(() => ClaraApi(baseUrl: address), throwsA(isA<HttpException>()));
    }
    expect(
      ClaraApi(baseUrl: 'https://example.test/api/v1/').baseUrl,
      'https://example.test/api/v1',
    );
    expect(
      ClaraApi(baseUrl: 'https://example.test').baseUrl,
      'https://example.test/api/v1',
    );
    expect(
      ClaraApi(baseUrl: 'https://example.test/family').baseUrl,
      'https://example.test/family/api/v1',
    );
    expect(
      ClaraApi(baseUrl: 'https://example.test/family/api/v1').baseUrl,
      'https://example.test/family/api/v1',
    );
    expect(
      ClaraApi(baseUrl: 'http://127.0.0.1:8080/api/v1').baseUrl,
      'http://127.0.0.1:8080/api/v1',
    );
    expect(
      ClaraApi(baseUrl: 'http://192.168.1.20:18081').baseUrl,
      'http://192.168.1.20:18081/api/v1',
    );
  });

  test('timeline counting keeps its default start in the offline snapshot', () {
    final created = DateTime(2026, 11, 30, 15);
    final defaultTimeline = Timeline.fromJson({
      'id': 'default',
      'startDate': '',
      'createdAt': created.millisecondsSinceEpoch,
    });

    expect(defaultTimeline.countingStart, created);
    expect(Timeline.fromJson(defaultTimeline.toJson()).countingStart, created);
    expect(
      Timeline.fromJson({
        ...defaultTimeline.toJson(),
        'startDate': '2025-03-12',
      }).countingStart,
      DateTime(2025, 3, 12),
    );
  });

  testWidgets('first launch starts with the server address', (tester) async {
    const storage = MethodChannel('clara/storage');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(storage, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(storage, null));
    await tester.pumpWidget(const ClaraApp());
    await tester.pumpAndSettle();

    expect(find.text('清来 Clara'), findsOneWidget);
    expect(find.text('Clara 实例地址'), findsOneWidget);
    expect(find.text('下一步'), findsOneWidget);
    expect(find.text('账号'), findsNothing);
    expect(find.text('首次初始化'), findsNothing);
  });

  testWidgets('slider drag returns the original challenge image coordinate', (
    tester,
  ) async {
    var confirmed = -1.0;
    const imageWidth = 280.0;
    final provider = _SliderCoordinateProvider();
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(size: Size(imageWidth, 844)),
          child: Scaffold(
            body: Center(
              child: SliderCaptchaClient(
                provider: provider,
                onConfirm: (value) async => confirmed = value,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.arrow_forward_rounded)),
    );
    await gesture.moveBy(const Offset(100, 0));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(confirmed * imageWidth, closeTo(100, 1));
  });

  testWidgets('capsule input fields expose their labels to semantics', (
    tester,
  ) async {
    final controller = TextEditingController();
    final focusNode = FocusNode();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClaraAccessibleTextField(
            label: '标题',
            controller: controller,
            focusNode: focusNode,
            maxLength: 100,
          ),
        ),
      ),
    );

    final fieldSemantics = find.bySemanticsLabel('标题');
    expect(fieldSemantics, findsOneWidget);
    final field = tester.getSemantics(fieldSemantics).getSemanticsData();
    expect(field.flagsCollection.isTextField, isTrue);
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration?.labelText,
      '标题',
    );
    controller.dispose();
    focusNode.dispose();
  });

  testWidgets('copy selection reuses the grid and caps selection at four', (
    tester,
  ) async {
    final ids = List.generate(5, (index) => 'media-$index');
    final selected = <String>{};
    final api = ClaraApi(baseUrl: 'http://127.0.0.1:1', token: 'test');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 330,
              child: StatefulBuilder(
                builder: (context, setState) => ClaraMediaGrid(
                  keys: ids,
                  api: api,
                  onReorder: (_, _) => fail('selection must not reorder items'),
                  onRemove: (_) => fail('selection must not remove items'),
                  selectedForCopy: selected,
                  onCopyToggle: (id) => setState(() {
                    if (!selected.remove(id)) selected.add(id);
                  }),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    Future<void> tapMedia(String id) async {
      await tester.tap(find.byKey(ValueKey(id)));
      await tester.pump();
    }

    for (final id in ids.take(4)) {
      await tapMedia(id);
    }
    await tapMedia(ids.last);
    expect(selected, ids.take(4).toSet());
    expect(find.byIcon(Icons.check), findsNWidgets(4));
    await tapMedia(ids.first);
    await tapMedia(ids.last);
    expect(selected, ids.skip(1).toSet());
  });

  testWidgets('six media grid supports cross-row drag and updates its cover', (
    tester,
  ) async {
    var mediaIds = List.generate(6, (index) => 'media-$index');
    late StateSetter update;
    final api = ClaraApi(baseUrl: 'http://127.0.0.1:1', token: 'test');
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return Scaffold(
              body: Center(
                child: SizedBox(
                  width: 330,
                  child: ClaraMediaGrid(
                    keys: mediaIds,
                    api: api,
                    onReorder: (from, to) => update(() {
                      final moved = mediaIds.removeAt(from);
                      mediaIds.insert(to, moved);
                    }),
                    onRemove: (key) => update(() => mediaIds.remove(key)),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );

    expect(find.bySemanticsLabel(RegExp('封面，素材 1，media-0')), findsOneWidget);
    final semantics = tester.ensureSemantics();
    Future<void> dragMedia(String source, String destination) async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.text(source)),
      );
      await tester.pump(const Duration(milliseconds: 550));
      await gesture.moveTo(tester.getCenter(find.text(destination)));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await dragMedia('media-0', 'media-2');
    expect(mediaIds, [
      'media-1',
      'media-2',
      'media-0',
      'media-3',
      'media-4',
      'media-5',
    ]);

    await dragMedia('media-1', 'media-5');
    expect(mediaIds, [
      'media-2',
      'media-0',
      'media-3',
      'media-4',
      'media-5',
      'media-1',
    ]);

    await dragMedia('media-5', 'media-2');
    expect(mediaIds, [
      'media-5',
      'media-2',
      'media-0',
      'media-3',
      'media-4',
      'media-1',
    ]);
    expect(find.bySemanticsLabel(RegExp('封面，素材 1，media-5')), findsOneWidget);
    final coverNode = tester.getSemantics(
      find.bySemanticsLabel(RegExp('封面，素材 1，media-5')),
    );
    final actionIds = coverNode.getSemanticsData().customSemanticsActionIds;
    for (final label in ['向后移动素材', '移除素材']) {
      expect(
        actionIds,
        contains(
          CustomSemanticsAction.getIdentifier(
            CustomSemanticsAction(label: label),
          ),
        ),
      );
    }
    semantics.dispose();
  });
}
