import 'dart:async';

import 'package:clara_app/android_hls_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _manager = MethodChannel('clara/hls-player');
const _player = MethodChannel('clara/hls-player/3');
final _url = Uri.parse(
  'http://127.0.0.1:9000/api/v1/media/v/hls/master.m3u8?k=1',
);

void main() {
  testWidgets('keeps the seek bar at the viewport bottom and falls back once', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    tester.view.padding = const FakeViewPadding(bottom: 24);
    addTearDown(tester.view.reset);
    final messenger = tester.binding.defaultBinaryMessenger;
    final playerCalls = <MethodCall>[];
    final disposed = <Object?>[];
    final firstFrames = <Duration>[];
    var errors = 0;
    messenger.setMockMethodCallHandler(_manager, (call) async {
      if (call.method == 'create') {
        expect(call.arguments, _url.toString());
        return 3;
      }
      if (call.method == 'dispose') disposed.add(call.arguments);
      return null;
    });
    messenger.setMockMethodCallHandler(_player, (call) async {
      playerCalls.add(call);
      return null;
    });

    Future<void> event(String method, [Object? payload]) =>
        messenger.handlePlatformMessage(
          _player.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, payload),
          ),
          (_) {},
        );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AndroidHlsPlayer(
            url: _url,
            onError: () => errors++,
            onFirstFrame: firstFrames.add,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(playerCalls.single.method, 'start');
    expect(find.text('正在准备视频…'), findsOneWidget);

    final playing = {
      'firstFrameMs': 150,
      'width': 640.0,
      'height': 360,
      'rotation': 0,
      'duration': 20000,
      'position': 0,
      'playing': true,
      'buffering': false,
    };
    await event('state', playing);
    await event('state', playing);
    await tester.pump();
    expect(find.byType(Texture), findsOneWidget);
    expect(find.text('正在准备视频…'), findsNothing);
    expect(firstFrames, [const Duration(milliseconds: 150)]);
    final seekBar = tester.getRect(find.byType(Slider));
    expect(seekBar.bottom, 776);
    expect(
      seekBar.top,
      greaterThan(tester.getBottomLeft(find.byType(Texture)).dy),
    );
    await tester.tap(find.byTooltip('暂停'));
    final dragStart = Offset(seekBar.left + 24, seekBar.center.dy);
    await tester.dragFrom(dragStart, seekBar.center - dragStart);
    expect(playerCalls.map((call) => call.method), ['start', 'toggle', 'seek']);
    expect(playerCalls.last.arguments, closeTo(10000, 500));

    // A portrait original may be coded as landscape with a 90° display rotation.
    for (final textureRotation in [0, 90]) {
      await event('state', {
        ...playing,
        'width': 3840.0,
        'height': 2160,
        'rotation': textureRotation,
        'displayAspectRatio': 9 / 16,
      });
      await tester.pump();
      final frame = tester.getSize(find.byType(AspectRatio));
      expect(frame.width / frame.height, closeTo(9 / 16, 0.001));
      expect(
        tester.widget<RotatedBox>(find.byType(RotatedBox)).quarterTurns,
        textureRotation ~/ 90,
      );
    }

    await event('error');
    await event('error');
    expect(errors, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(disposed, [3]);
    messenger.setMockMethodCallHandler(_manager, null);
    messenger.setMockMethodCallHandler(_player, null);
  });

  testWidgets('releases a player created after the preview is dismissed', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final creation = Completer<int>();
    final disposed = <Object?>[];
    messenger.setMockMethodCallHandler(_manager, (call) async {
      if (call.method == 'create') return creation.future;
      if (call.method == 'dispose') disposed.add(call.arguments);
      return null;
    });

    await tester.pumpWidget(
      MaterialApp(
        home: AndroidHlsPlayer(
          url: _url,
          onError: () => fail('unexpected error'),
        ),
      ),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    creation.complete(3);
    await tester.pump();
    expect(disposed, [3]);
    messenger.setMockMethodCallHandler(_manager, null);
  });
}
