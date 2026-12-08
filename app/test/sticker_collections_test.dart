import 'dart:ui' as ui;

import 'package:clara_app/api.dart';
import 'package:clara_app/sticker_collections.dart';
import 'package:clara_app/sticker_photo_import.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('new collection opens its detail and can be disabled', (
    tester,
  ) async {
    final api = _StickerAdminApi();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: StickerCollections(api: api)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('还没有表情集合。新建后即可批量添加照片。'), findsOneWidget);

    await tester.tap(find.text('新建集合'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '日常');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('日常'), findsOneWidget);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      true,
    );

    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      false,
    );
    expect(api.pack?['enabled'], false);

    await tester.tap(find.text('添加表情'));
    await tester.pumpAndSettle();
    expect(find.text('本机相册'), findsOneWidget);
    expect(find.text('NAS 目录'), findsOneWidget);
    expect(find.text('AI 相册'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('photo compression preserves aspect ratio and transparency', () async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawRect(
      const Rect.fromLTWH(0, 0, 500, 300),
      Paint()..color = Colors.red,
    );
    final picture = recorder.endRecording();
    final photo = await picture.toImage(1200, 600);
    final original = (await photo.toByteData(format: ui.ImageByteFormat.png))!;
    photo.dispose();
    picture.dispose();

    final png = await compressStickerPhoto(original.buffer.asUint8List());
    expect(png.length, lessThanOrEqualTo(1024 * 1024));
    final codec = await ui.instantiateImageCodec(png);
    final frame = await codec.getNextFrame();
    expect(frame.image.width, 512);
    expect(frame.image.height, 256);
    final pixels = (await frame.image.toByteData())!;
    expect(pixels.getUint8(3), 255);
    expect(pixels.getUint8(pixels.lengthInBytes - 1), 0);
    frame.image.dispose();
    codec.dispose();
  });
}

class _StickerAdminApi extends ClaraApi {
  _StickerAdminApi() : super(baseUrl: 'https://example.test/api/v1');
  Map<String, dynamic>? pack;

  @override
  Future<Map<String, dynamic>> instanceAdminJson(
    String method,
    String path, {
    Object? body,
  }) async {
    if (method == 'GET' && path == '/stickers') {
      return {
        'items': [if (pack != null) Map<String, dynamic>.of(pack!)],
      };
    }
    if (method == 'POST' && path == '/sticker-packs') {
      return pack = {
        'id': 'pack',
        'name': (body as Map)['name'],
        'enabled': true,
        'stickers': <Map<String, dynamic>>[],
      };
    }
    if (method == 'PATCH' && path == '/sticker-packs/pack') {
      pack!.addAll(body as Map<String, dynamic>);
      return pack!;
    }
    throw StateError('Unexpected request $method $path');
  }
}
