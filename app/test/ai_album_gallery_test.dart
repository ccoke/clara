import 'package:clara_app/ai_album_gallery.dart';
import 'package:clara_app/api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _AlbumApi extends ClaraApi {
  _AlbumApi({this.extraPhotos = 0})
    : super(baseUrl: 'https://clara.test/api/v1');

  final int extraPhotos;
  final requests = <(DateTime?, String, int)>[];

  @override
  Future<
    ({
      List<Map<String, dynamic>> items,
      Map<String, dynamic> source,
      int? nextOffset,
    })
  >
  aiAlbumMedia(
    String timelineId,
    int personId, {
    DateTime? date,
    String kind = 'all',
    int offset = 0,
  }) async {
    requests.add((date, kind, offset));
    final name = switch ((date?.day, kind, offset)) {
      (2, 'all', 0) => '生日照片.jpg',
      (2, 'all', 7) => '生日影片.mp4',
      (2, 'video', _) => '生日影片.mp4',
      (3, _, _) => '隔天照片.jpg',
      _ => '其他照片.jpg',
    };
    return (
      items: [
        {
          'id': name,
          'path': name,
          'name': name,
          'mediaType': name.endsWith('.mp4') ? 'video' : 'image',
        },
        if (date?.day == 2 && kind == 'all' && offset == 7)
          for (var index = 0; index < extraPhotos; index++)
            {
              'id': 'photo-$index',
              'path': '照片 $index.jpg',
              'name': '照片 $index.jpg',
              'mediaType': 'image',
            },
      ],
      source: {'previewEnabled': false},
      nextOffset: date?.day == 2 && kind == 'all' && offset == 0 ? 7 : null,
    );
  }
}

Future<void> _openAlbum(
  WidgetTester tester,
  _AlbumApi api,
  DateTime date, {
  required ValueChanged<List<AIAlbumGalleryAsset>?> onSelected,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async => onSelected(
              await showAIAlbumGallery(
                context,
                api: api,
                timelineId: 'family',
                personId: 7,
                personName: '林',
                initialDate: date,
              ),
            ),
            child: const Text('打开 AI 相册'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开 AI 相册'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'opens on the capsule date and preserves selected media across filters',
    (tester) async {
      final api = _AlbumApi();
      final capsuleDate = DateTime(2026, 1, 2);
      List<AIAlbumGalleryAsset>? selection;
      await _openAlbum(
        tester,
        api,
        capsuleDate,
        onSelected: (assets) => selection = assets,
      );
      expect(api.requests, [(capsuleDate, 'all', 0)]);
      expect(find.text('生日照片.jpg'), findsOneWidget);
      await tester.tap(find.byTooltip('选择 生日照片.jpg'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('加载更多'));
      await tester.pumpAndSettle();
      expect(api.requests.last, (capsuleDate, 'all', 7));
      expect(find.text('生日影片.mp4'), findsOneWidget);

      await tester.tap(find.text('视频'));
      await tester.pumpAndSettle();
      expect(api.requests.last, (capsuleDate, 'video', 0));
      expect(find.text('生日照片.jpg'), findsNothing);
      expect(find.text('生日影片.mp4'), findsOneWidget);

      await tester.tap(find.byTooltip('更改日期'));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);
      await tester.tap(find.text('3'));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(api.requests.last, (DateTime(2026, 1, 3), 'video', 0));

      await tester.tap(find.byTooltip('清除日期筛选'));
      await tester.pumpAndSettle();
      expect(api.requests.last, (null, 'video', 0));
      expect(find.text('选择日期'), findsOneWidget);

      await tester.tap(find.text('导入（1）'));
      await tester.pumpAndSettle();
      expect(selection?.single.name, '生日照片.jpg');
    },
  );

  testWidgets('selects all date results and clears only the active tab', (
    tester,
  ) async {
    final api = _AlbumApi(extraPhotos: 30);
    final date = DateTime(2026, 1, 2);
    List<AIAlbumGalleryAsset>? selection;
    await _openAlbum(
      tester,
      api,
      date,
      onSelected: (value) => selection = value,
    );

    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(api.requests, [(date, 'all', 0), (date, 'all', 7)]);
    expect(find.text('导入（32）'), findsOneWidget);
    expect(find.text('取消全选'), findsOneWidget);

    await tester.tap(find.text('视频'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消全选'));
    await tester.pumpAndSettle();
    expect(find.text('导入（31）'), findsOneWidget);

    await tester.tap(find.byTooltip('清除日期筛选'));
    await tester.pumpAndSettle();
    expect(find.text('全选'), findsNothing);
    await tester.tap(find.text('导入（31）'));
    await tester.pumpAndSettle();
    expect(selection, hasLength(31));
    expect(selection!.every((asset) => !asset.isVideo), isTrue);
  });
}
