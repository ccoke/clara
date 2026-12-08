import 'package:clara_app/api.dart';
import 'package:clara_app/capsule_comments.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _StickerApi extends ClaraApi {
  _StickerApi() : super(baseUrl: 'http://127.0.0.1:1');

  static const smile = {
    'id': 'smile',
    'version': 1,
    'pack': '日常',
    'packId': 'daily',
    'altText': '微笑',
  };
  static const cat = {
    'id': 'cat',
    'version': 2,
    'pack': '猫咪',
    'packId': 'cats',
    'altText': '猫猫挥手',
  };

  final entries = <Map<String, dynamic>>[];
  final recent = <Map<String, dynamic>>[];
  bool catsEnabled = true;
  int feedLoads = 0;
  Map<String, dynamic>? sent;
  String? sentBody;

  @override
  Future<List<Map<String, dynamic>>> comments(String capsuleId) async =>
      entries;

  @override
  Future<StickerFeed> stickerFeed() async {
    feedLoads++;
    return (items: [smile, if (catsEnabled) cat], recent: List.of(recent));
  }

  @override
  Future<void> commentSticker(
    String capsuleId,
    Map<String, dynamic> sticker, {
    String? parentId,
    String? body,
    List<String> mentionIds = const [],
    List<String> mediaIds = const [],
  }) async {
    sent = sticker;
    sentBody = body;
    recent.insert(0, sticker);
  }
}

void main() {
  testWidgets('published comment images open full screen at the tapped item', (
    tester,
  ) async {
    final api = _StickerApi();
    api.entries.add({
      'id': 'comment',
      'userName': '家庭成员',
      'stickerId': 'cat',
      'stickerVersion': 2,
      'stickerAlt': '猫猫挥手',
      'mediaIds': ['photo1', 'photo2', 'photo3', 'photo4'],
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(300, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              CapsuleComments(
                api: api,
                capsuleId: 'capsule',
                anchor: GlobalKey(),
                onPosted: () {},
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    void expectPreview(Uri uri) {
      final images = find.descendant(
        of: find.byType(InteractiveViewer),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Image &&
              widget.image is NetworkImage &&
              (widget.image as NetworkImage).url == uri.toString(),
        ),
      );
      expect(images, findsOneWidget);
    }

    await tester.tap(find.byTooltip('查看表情：猫猫挥手'));
    await tester.pumpAndSettle();
    expect(find.text('1 / 1'), findsOneWidget);
    expectPreview(api.stickerImage('cat', 2));
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('查看照片 3'));
    await tester.pumpAndSettle();
    expect(find.text('3 / 4'), findsOneWidget);
    expectPreview(api.mediaImage('photo3'));

    await tester.fling(find.byType(PageView), const Offset(-250, 0), 900);
    await tester.pumpAndSettle();
    expect(find.text('4 / 4'), findsOneWidget);
    expectPreview(api.mediaImage('photo4'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('selects by collection and shows only usable recent stickers', (
    tester,
  ) async {
    final api = _StickerApi();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              CapsuleComments(
                api: api,
                capsuleId: 'capsule',
                anchor: GlobalKey(),
                onPosted: () {},
              ),
            ],
          ),
        ),
      ),
    );

    Future<void> openComposer() async {
      await tester.tap(find.text('写下你的回应'));
      await tester.pumpAndSettle();
    }

    Future<void> openStickers() async {
      await tester.tap(find.byTooltip('选择表情'));
      await tester.pumpAndSettle();
    }

    await openComposer();
    await tester.enterText(find.byType(TextField), '在吗');
    await openStickers();
    expect(find.byTooltip('微笑'), findsOneWidget);

    await tester.tap(find.widgetWithText(ChoiceChip, '最近使用'));
    await tester.pumpAndSettle();
    expect(find.text('还没有最近使用的表情'), findsOneWidget);

    await tester.tap(find.widgetWithText(ChoiceChip, '猫咪'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('微笑'), findsNothing);
    await tester.tap(find.byTooltip('猫猫挥手'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InputChip, '猫猫挥手'), findsOneWidget);
    expect(api.sent, isNull);

    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(api.sent, _StickerApi.cat);
    expect(api.sentBody, '在吗');

    await openComposer();
    await openStickers();
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '最近使用'))
          .selected,
      isTrue,
    );
    expect(find.byTooltip('猫猫挥手'), findsOneWidget);

    api.catsEnabled = false;
    await tester.tap(find.byTooltip('收起表情'));
    await tester.pumpAndSettle();
    await openStickers();
    expect(api.feedLoads, 3);
    expect(find.text('猫咪'), findsNothing);
    await tester.tap(find.widgetWithText(ChoiceChip, '最近使用'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('猫猫挥手'), findsNothing);
    expect(find.text('还没有最近使用的表情'), findsOneWidget);
  });
}
