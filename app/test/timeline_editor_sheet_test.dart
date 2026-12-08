import 'package:clara_app/api.dart';
import 'package:clara_app/timeline_admin.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('timeline form keeps save reachable above the keyboard', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 720);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetViewInsets);

    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showModalBottomSheet<bool>(
                context: context,
                isScrollControlled: true,
                useSafeArea: true,
                builder: (_) => TimelineEditorSheet(
                  save: (name, _) async {
                    attempts++;
                    if (attempts == 1) {
                      throw ClaraApiException('时间线名称已存在', 409, null);
                    }
                    expect(name, '家庭日记');
                  },
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('请输入时间线名称'), findsOneWidget);
    expect(attempts, 0);

    await tester.enterText(find.byType(TextFormField), '家庭日记');
    tester.view.viewInsets = const FakeViewPadding(bottom: 380);
    await tester.pumpAndSettle();
    final button = find.widgetWithText(FilledButton, '保存');
    expect(tester.getBottomRight(button).dy, lessThanOrEqualTo(340));
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('时间线名称已存在'), findsOneWidget);
    expect(find.text('家庭日记'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.byType(TimelineEditorSheet), findsNothing);
  });
}
