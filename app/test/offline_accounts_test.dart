import 'dart:convert';
import 'dart:io';

import 'package:clara_app/offline_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('clara/storage');
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('clara-accounts-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => root.path);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await root.delete(recursive: true);
  });

  test(
    'migrates the old session and switches between stored accounts',
    () async {
      const firstServer = 'https://first.example/api/v1';
      const secondServer = 'https://second.example/api/v1';
      const user = {'id': 'user', 'login': 'owner', 'name': 'Owner'};
      final firstKey = OfflineStore.accountKey(firstServer, 'user');
      final secondKey = OfflineStore.accountKey(secondServer, 'user');
      await File('${root.path}/clara_session.json').writeAsString(
        jsonEncode({'server': firstServer, 'token': 'first', 'user': user}),
      );
      expect((await OfflineStore.loadSession())?['server'], firstServer);
      await OfflineStore.saveSession(
        server: secondServer,
        token: 'second',
        user: user,
      );
      await OfflineStore.rememberProfile(firstServer, 'first', {
        ...user,
        'name': 'First',
      });
      expect((await OfflineStore.loadSession())?['server'], secondServer);
      expect(
        (await OfflineStore.loadAccounts())[firstKey]?['user']['name'],
        'First',
      );
      await OfflineStore.expireSession(firstKey);
      expect((await OfflineStore.loadAccounts())[firstKey]?['token'], isNull);
      expect((await OfflineStore.loadSession())?['token'], 'second');
      await OfflineStore.clearSession();
      expect(await OfflineStore.loadSession(), isNull);
      expect((await OfflineStore.loadAccounts()).keys, [firstKey]);
      expect(
        (await OfflineStore.loadAccounts()).containsKey(secondKey),
        isFalse,
      );
    },
  );

  test(
    'keeps offline data separate for accounts on the same instance',
    () async {
      Future<OfflineStore> open(String user) => OfflineStore.open(
        server: 'https://server.example/api/v1',
        instanceId: 'instance',
        userId: user,
        historyGeneration: 1,
        permissionRevision: 1,
      );
      final first = await open('one');
      await first.saveTimelines([
        {'id': 'private'},
      ]);
      expect(await (await open('two')).timelines(), isEmpty);
      expect(await (await open('one')).timelines(), [
        {'id': 'private'},
      ]);
    },
  );
}
