import 'package:clara_app/api.dart';
import 'package:clara_app/register_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _RegisterApi extends ClaraApi {
  _RegisterApi() : super(baseUrl: 'http://localhost');

  @override
  Future<Map<String, dynamic>> register(
    String account,
    String password,
    String name,
    String inviteToken,
  ) async {
    if (inviteToken != 'valid') {
      throw ClaraApiException('邀请无效或已过期', 400, {'code': 'invalid_invite'});
    }
    return {};
  }
}

void main() {
  testWidgets('invalid invitation stays on the page and allows correction', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => RegisterPage(api: _RegisterApi()),
                ),
              ),
              child: const Text('注册'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('注册'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), '家人');
    await tester.enterText(fields.at(1), 'family');
    await tester.enterText(fields.at(2), 'secret12');
    await tester.enterText(fields.at(3), 'wrong');
    await tester.tap(find.text('创建账号'));
    await tester.pumpAndSettle();
    expect(find.byType(RegisterPage), findsOneWidget);
    final invitation = tester.widget<TextFormField>(fields.at(3));
    expect(invitation.forceErrorText, '邀请无效或已过期');
    expect(find.text('family'), findsOneWidget);
    await tester.enterText(fields.at(3), 'valid');
    await tester.pump();
    await tester.tap(find.text('创建账号'));
    await tester.pumpAndSettle();
    expect(find.byType(RegisterPage), findsNothing);
  });
}
