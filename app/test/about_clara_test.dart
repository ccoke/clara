import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clara_app/about_clara.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _LocalHttpOverrides extends HttpOverrides {}

void main() {
  testWidgets('reads the APK version and opens the project website', (
    tester,
  ) async {
    const officialSite = String.fromEnvironment(
      'CLARA_OFFICIAL_SITE',
      defaultValue: 'https://clara.itcp.site/',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    const about = MethodChannel('clara/about');
    const browser = MethodChannel('clara/sharing');
    MethodCall? browserCall;
    messenger.setMockMethodCallHandler(about, (call) async {
      expect(call.method, 'installedVersion');
      return {'version': '2.3.4', 'versionCode': 2030400};
    });
    messenger.setMockMethodCallHandler(browser, (call) async {
      browserCall = call;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(about, null);
      messenger.setMockMethodCallHandler(browser, null);
    });

    await tester.pumpWidget(const MaterialApp(home: AboutClaraPage()));
    await tester.pumpAndSettle();

    expect(find.text('当前版本 2.3.4'), findsOneWidget);
    expect(find.text('版本更新'), findsOneWidget);
    expect(find.text('清理素材缓存'), findsOneWidget);
    expect(find.text(Uri.parse(officialSite).authority), findsOneWidget);
    expect(find.text('© 2026 清来 Clara'), findsOneWidget);
    await tester.tap(find.text('官网'));
    await tester.pumpAndSettle();

    expect(browserCall?.method, 'openGuestLink');
    expect(browserCall?.arguments, officialSite);
  });

  testWidgets(
    'downloads with progress, asks before installing, and reuses the APK',
    (tester) async {
      final cache = Directory.systemTemp.createTempSync('clara-update-test');
      final partial = File('${cache.path}/2030500.apk.part');
      final apk = File('${cache.path}/2030500.apk');
      final finishDownload = Completer<void>();
      const about = MethodChannel('clara/about');
      final messenger = tester.binding.defaultBinaryMessenger;
      final installed = <int>[];
      var downloads = 0;
      final bytes = List.filled(1024, 42);
      messenger.setMockMethodCallHandler(about, (call) async {
        switch (call.method) {
          case 'installedVersion':
            return {'version': '2.3.4', 'versionCode': 2030400};
          case 'validateUpdatePackage':
            expect(call.arguments['versionCode'], 2030500);
            expect(call.arguments['size'], bytes.length);
            if (call.arguments['complete'] == true) {
              expect(partial.readAsBytesSync(), bytes);
              partial.renameSync(apk.path);
            }
            return apk.existsSync();
          case 'updateDownloadPath':
            return partial.path;
          case 'installUpdatePackage':
            installed.add(call.arguments as int);
            return null;
          default:
            fail('Unexpected method ${call.method}');
        }
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(about, null);
        cache.deleteSync(recursive: true);
      });

      await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(() async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((request) async {
            final response = request.response;
            switch (request.uri.path) {
              case '/releases/latest/download/latest.json':
                await response.redirect(
                  Uri.parse('/assets/latest.json'),
                  status: HttpStatus.found,
                );
                return;
              case '/assets/latest.json':
                response.write(
                  jsonEncode({
                    'version': '2.3.5',
                    'versionCode': 2030500,
                    'platform': 'android',
                    'status': '已发布',
                    'file': 'clara-2.3.5.apk',
                    'size': bytes.length,
                    'sha256': 'a' * 64,
                  }),
                );
              case '/releases/download/v2.3.5/clara-2.3.5.apk':
                downloads++;
                response.contentLength = bytes.length;
                response.bufferOutput = false;
                response.add(bytes.take(512).toList());
                await response.flush();
                await finishDownload.future;
                response.add(bytes.skip(512).toList());
              default:
                response.statusCode = HttpStatus.notFound;
            }
            await response.close();
          });

          Future<void> waitForText(String text) async {
            final deadline = DateTime.now().add(const Duration(seconds: 5));
            while (find.text(text).evaluate().isEmpty &&
                DateTime.now().isBefore(deadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
              await tester.pump(const Duration(milliseconds: 50));
            }
            expect(find.text(text), findsOneWidget);
            await tester.pump(const Duration(milliseconds: 250));
          }

          try {
            final site = Uri.parse('http://127.0.0.1:${server.port}/');
            await tester.pumpWidget(
              MaterialApp(home: AboutClaraPage(releaseRepository: site)),
            );
            await waitForText('当前版本 2.3.4');
            await tester.tap(find.text('版本更新'));
            await waitForText('立即下载');
            expect(downloads, 0);

            await tester.tap(find.text('立即下载'));
            await waitForText('50%');
            expect(find.text('正在下载安装包'), findsOneWidget);
            expect(installed, isEmpty);

            finishDownload.complete();
            await waitForText('立即安装');
            expect(find.text('安装 2.3.5？'), findsOneWidget);
            expect(installed, isEmpty);
            await tester.tap(find.text('稍后').hitTestable());
            await tester.pumpAndSettle();

            await tester.tap(find.text('版本更新'));
            await waitForText('立即安装');
            expect(downloads, 1);
            expect(find.text('立即下载'), findsNothing);
            await tester.tap(find.text('立即安装'));
            await tester.pumpAndSettle();
            expect(installed, [2030500]);
          } finally {
            await server.close(force: true);
          }
        }, _LocalHttpOverrides()),
      );
    },
  );
}
