import 'package:clara_app/api.dart';
import 'package:clara_app/capsule_location.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('location picker selects recent, locates, edits and clears', (
    tester,
  ) async {
    const channel = MethodChannel('clara/location');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async {
      return {'label': '当前位置', 'latitude': 31.2, 'longitude': 121.4};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    CapsuleLocation? value = const CapsuleLocation('原地点');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              child: const Text('编辑地点'),
              onPressed: () async {
                final result = await showCapsuleLocationPicker(
                  context,
                  current: value,
                  recent: Future.value([const CapsuleLocation('公园')]),
                );
                if (result != null) value = result.location;
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('编辑地点'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('公园'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存地点'));
    await tester.pumpAndSettle();
    expect(value, const CapsuleLocation('公园'));

    await tester.tap(find.text('编辑地点'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('使用当前位置'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '家');
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存地点'));
    await tester.pumpAndSettle();
    expect(value, const CapsuleLocation('家', latitude: 31.2, longitude: 121.4));

    await tester.tap(find.text('编辑地点'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移除地点'));
    await tester.pumpAndSettle();
    expect(value, isNull);
  });
}
