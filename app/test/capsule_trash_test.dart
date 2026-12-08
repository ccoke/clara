import 'package:clara_app/api.dart';
import 'package:clara_app/capsule_trash.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('trash previews content and confirms permanent deletion', (
    tester,
  ) async {
    final api = ClaraApi(baseUrl: 'http://localhost:8080');
    var title = '第一条胶囊';
    var removed = false;
    var purges = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: CapsuleTrashPage(
          api: api,
          timelineName: '家庭',
          cacheScope: null,
          dateLabel: (_) => '2026年11月29日',
          load: () async => [
            if (!removed)
              CapsuleItem(
                id: 'cap',
                timelineId: 'family',
                title: title,
                body: '这一刻的完整内容',
                eventDate: DateTime(2026, 11, 29),
                milestone: true,
                deleted: true,
              ),
          ],
          canManage: (_) => true,
          edit: (_) async => title = '编辑后的胶囊',
          restore: (_) async => removed = true,
          purge: (_) async {
            purges++;
            removed = true;
          },
          describeError: (error) => error.toString(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('这一刻的完整内容'), findsOneWidget);
    await tester.tap(find.text('第一条胶囊'));
    await tester.pumpAndSettle();
    expect(find.text('胶囊预览'), findsOneWidget);
    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    expect(find.text('编辑后的胶囊'), findsOneWidget);
    expect(find.text('胶囊预览'), findsOneWidget);

    Future<void> openDelete() async {
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('彻底删除'));
      await tester.pumpAndSettle();
    }

    await openDelete();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(purges, 0);
    expect(find.text('编辑后的胶囊'), findsOneWidget);
    await openDelete();
    await tester.tap(find.text('彻底删除'));
    await tester.pumpAndSettle();
    expect(purges, 1);
    expect(find.text('回收站是空的'), findsOneWidget);
  });
}
