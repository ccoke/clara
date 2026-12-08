import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// Durable, account-scoped offline state stored in Android's private app files.
class OfflineStore {
  OfflineStore._(this._file, this._data);

  static const _channel = MethodChannel('clara/storage');
  static Future<void> _sessionWrites = Future.value();
  static Future<File>? _androidSessionFile;

  final File _file;
  final Map<String, dynamic> _data;
  Future<void> _writes = Future.value();

  static Future<String> _root() async {
    final path = await _channel.invokeMethod<String>('getAppFilesDir');
    if (path == null || path.isEmpty) {
      throw const FileSystemException('无法访问应用私有存储目录');
    }
    return path;
  }

  static Future<OfflineStore> open({
    required String server,
    required String instanceId,
    required String userId,
    required int historyGeneration,
    required int permissionRevision,
  }) async {
    final root = await _root();
    final key = base64Url
        .encode(utf8.encode('$server|$instanceId|$userId'))
        .replaceAll('=', '');
    final file = File('$root/clara_offline_$key.json');
    Map<String, dynamic> data = {
      'snapshots': <String, dynamic>{},
      'pending': <dynamic>[],
      'assets': <String, dynamic>{},
      'instanceId': instanceId,
      'userId': userId,
      'historyGeneration': historyGeneration,
      'permissionRevision': permissionRevision,
      'cursors': <String, dynamic>{},
    };
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) data = Map<String, dynamic>.from(decoded);
      } on FormatException {
        final corrupt = File(
          '${file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}',
        );
        await file.rename(corrupt.path);
      }
    }
    data.putIfAbsent('snapshots', () => <String, dynamic>{});
    data.putIfAbsent('pending', () => <dynamic>[]);
    data.putIfAbsent('assets', () => <String, dynamic>{});
    data.putIfAbsent('cursors', () => <String, dynamic>{});
    final sameHistory = data['historyGeneration'] == historyGeneration;
    final samePermissions = data['permissionRevision'] == permissionRevision;
    if (!sameHistory || !samePermissions) {
      data['snapshots'] = <String, dynamic>{};
      data['cursors'] = <String, dynamic>{};
    }
    data['instanceId'] = instanceId;
    data['userId'] = userId;
    data['historyGeneration'] = historyGeneration;
    data['permissionRevision'] = permissionRevision;
    return OfflineStore._(file, data);
  }

  static Future<void> saveSession({
    required String server,
    required String token,
    required Map<String, dynamic> user,
    Map<String, dynamic>? instance,
  }) async {
    await _editSessions((state) {
      final key = accountKey(server, '${user['id']}');
      state.accounts[key] = {
        'server': server,
        'token': token,
        'user': user,
        'instance': instance,
      };
      state.active = key;
    });
  }

  static String accountKey(String server, String userId) =>
      jsonEncode([server, userId]);

  static Future<Map<String, dynamic>?> loadSession() async {
    await _sessionWrites;
    final state = await _readSessions(await _getSessionFile());
    return state.accounts[state.active];
  }

  static Future<Map<String, Map<String, dynamic>>> loadAccounts() async {
    await _sessionWrites;
    return (await _readSessions(await _getSessionFile())).accounts;
  }

  static Future<void> rememberProfile(
    String server,
    String token,
    Map<String, dynamic> user,
  ) => _editSessions((state) {
    final account = state.accounts[accountKey(server, '${user['id']}')];
    if (account?['token'] == token) account!['user'] = user;
  });

  static Future<void> expireSession(String key) => _editSessions((state) {
    state.accounts[key]?.remove('token');
    if (state.active == key) state.active = null;
  });

  static Future<void> forgetAccount(String key) => _editSessions((state) {
    state.accounts.remove(key);
    if (state.active == key) state.active = null;
  });

  static Future<void> _editSessions(void Function(_SavedSessions) edit) {
    final write = _sessionWrites.then((_) async {
      final file = await _getSessionFile();
      final state = await _readSessions(file);
      edit(state);
      await _writeAtomic(
        file,
        jsonEncode({'active': state.active, 'accounts': state.accounts}),
      );
    });
    _sessionWrites = write.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return write;
  }

  static Future<_SavedSessions> _readSessions(File file) async {
    if (!await file.exists()) return _SavedSessions(null, {});
    try {
      final value = jsonDecode(await file.readAsString());
      if (value is Map) {
        if (value['accounts'] case final Map accounts) {
          return _SavedSessions(
            value['active'] is String ? value['active'] as String : null,
            {
              for (final entry in accounts.entries)
                if (entry.key is String &&
                    entry.value is Map &&
                    (entry.value as Map)['server'] is String &&
                    (entry.value as Map)['user'] is Map)
                  entry.key as String: Map<String, dynamic>.from(
                    entry.value as Map,
                  ),
            },
          );
        }
        // Import the original one-account session format on the next write.
        if (value['server'] case final String server) {
          if (value['user'] case final Map user when user['id'] is String) {
            final key = accountKey(server, user['id'] as String);
            return _SavedSessions(key, {key: Map<String, dynamic>.from(value)});
          }
        }
      }
    } on FormatException {
      return _SavedSessions(null, {});
    }
    return _SavedSessions(null, {});
  }

  static Future<void> saveConnectedServer(String server) async {
    final file = File('${await _root()}/clara_connected_server');
    await _writeAtomic(file, server);
  }

  static Future<String?> loadConnectedServer() async {
    final file = File('${await _root()}/clara_connected_server');
    if (!await file.exists()) return null;
    final server = (await file.readAsString()).trim();
    return server.isEmpty ? null : server;
  }

  static Future<void> clearSession() => _editSessions((state) {
    state.accounts.remove(state.active);
    state.active = null;
  });

  static Future<File> _getSessionFile() async => Platform.isAndroid
      ? (_androidSessionFile ??= _openAndroidSessionFile())
      : File('${await _root()}/clara_session.json');

  static Future<File> _openAndroidSessionFile() async {
    try {
      final path = await _channel.invokeMethod<String>('getNoBackupFilesDir');
      if (path == null || path.isEmpty) {
        throw const FileSystemException('无法访问会话存储目录');
      }
      final file = File('$path/clara_session.json');
      if (!await file.exists()) {
        final legacy = File('${await _root()}/clara_session.json');
        if (await legacy.exists()) await legacy.rename(file.path);
      }
      return file;
    } catch (_) {
      _androidSessionFile = null;
      rethrow;
    }
  }

  static Future<String?> loadAppearance() async {
    final file = File('${await _root()}/clara_appearance');
    if (!await file.exists()) return null;
    return (await file.readAsString()).trim();
  }

  static Future<void> saveAppearance(String mode) async {
    final file = File('${await _root()}/clara_appearance');
    await _writeAtomic(file, mode);
  }

  Future<List<Map<String, dynamic>>> capsules(String timelineId) async {
    final snapshots = Map<String, dynamic>.from(_data['snapshots'] as Map);
    final values = snapshots[timelineId];
    if (values is! List) return [];
    return values
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<List<Map<String, dynamic>>> timelines() async =>
      ((_data['timelines'] as List?) ?? const <dynamic>[])
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();

  Future<void> saveTimelines(List<Map<String, dynamic>> timelines) async {
    _data['timelines'] = timelines;
    await _save();
  }

  Future<void> saveCapsules(
    String timelineId,
    List<Map<String, dynamic>> capsules,
  ) async {
    final snapshots = Map<String, dynamic>.from(_data['snapshots'] as Map);
    snapshots[timelineId] = capsules;
    _data['snapshots'] = snapshots;
    await _save();
  }

  int syncCursor(String timelineId) {
    final cursors = Map<String, dynamic>.from(_data['cursors'] as Map);
    return (cursors[timelineId] as num?)?.toInt() ?? 0;
  }

  Future<void> saveSyncState(
    String timelineId, {
    required int cursor,
    required int historyGeneration,
    required int permissionRevision,
  }) async {
    final cursors = Map<String, dynamic>.from(_data['cursors'] as Map);
    cursors[timelineId] = cursor;
    _data['cursors'] = cursors;
    _data['historyGeneration'] = historyGeneration;
    _data['permissionRevision'] = permissionRevision;
    await _save();
  }

  Future<void> invalidateSnapshots() async {
    _data['snapshots'] = <String, dynamic>{};
    _data['cursors'] = <String, dynamic>{};
    await _save();
  }

  List<Map<String, dynamic>> get pendingOperations => (_data['pending'] as List)
      .whereType<Map>()
      .map((item) => Map<String, dynamic>.from(item))
      .toList();

  int get historyGeneration =>
      (_data['historyGeneration'] as num?)?.toInt() ?? 1;

  int get permissionRevision =>
      (_data['permissionRevision'] as num?)?.toInt() ?? 1;

  String get mediaCacheScope => jsonEncode([
    _file.uri.pathSegments.last,
    historyGeneration,
    permissionRevision,
  ]);

  List<({String sourceId, String path})> get webDavBookmarks => [
    if (_data['webDavBookmarks'] case final List<dynamic> entries)
      for (final entry in entries)
        if (entry case {
          'sourceId': final String sourceId,
          'path': final String path,
        })
          (sourceId: sourceId, path: path),
  ];

  Future<void> saveWebDavBookmarks(
    List<({String sourceId, String path})> entries,
  ) {
    _data['webDavBookmarks'] = [
      for (final entry in entries)
        {'sourceId': entry.sourceId, 'path': entry.path},
    ];
    return _save();
  }

  Future<void> queue(Map<String, dynamic> operation) async {
    final pending = pendingOperations;
    if (pending.any(
      (item) => item['operationId'] == operation['operationId'],
    )) {
      return;
    }
    pending.add(operation);
    _data['pending'] = pending;
    await _save();
  }

  Future<void> replacePending(Map<String, dynamic> operation) async {
    _data['pending'] = pendingOperations.map((item) {
      return item['operationId'] == operation['operationId'] ? operation : item;
    }).toList();
    await _save();
  }

  Future<String> cacheLocalMedia({
    required String mediaId,
    required String sourcePath,
    String? sourceName,
  }) async {
    final assets = Map<String, dynamic>.from(_data['assets'] as Map);
    final existing = assets[mediaId];
    if (existing is String && await File(existing).exists()) return existing;
    final accountKey = _file.uri.pathSegments.last.replaceFirst('.json', '');
    final root = '${_file.parent.path}/offline_media/$accountKey';
    final filename = (sourceName ?? File(sourcePath).uri.pathSegments.last)
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final pathExtension = RegExp(r'\.[A-Za-z0-9]+$').stringMatch(sourcePath);
    final filenameWithExtension =
        pathExtension != null && !RegExp(r'\.[A-Za-z0-9]+$').hasMatch(filename)
        ? '$filename$pathExtension'
        : filename;
    final destination = File('$root/${mediaId}_$filenameWithExtension');
    await destination.parent.create(recursive: true);
    await File(sourcePath).copy(destination.path);
    (_data['assets'] as Map)[mediaId] = destination.path;
    await _save();
    return destination.path;
  }

  Future<void> aliasLocalMedia(String existingId, String aliasId) async {
    final assets = Map<String, dynamic>.from(_data['assets'] as Map);
    final path = assets[existingId];
    if (path is String) {
      assets[aliasId] = path;
      _data['assets'] = assets;
      await _save();
    }
  }

  Future<void> discardUnlinkedMedia(String mediaId) async {
    final assets = _data['assets'] as Map;
    final path = assets.remove(mediaId);
    if (path is! String) return;
    await _save();
    if (!assets.containsValue(path)) {
      final file = File(path);
      if (await file.exists()) await file.delete();
    }
  }

  Future<String?> localMediaPath(String mediaId) async {
    final assets = Map<String, dynamic>.from(_data['assets'] as Map);
    final path = assets[mediaId];
    if (path is String && await File(path).exists()) return path;
    return null;
  }

  Future<void> complete(String operationId) async {
    _data['pending'] = pendingOperations
        .where((item) => item['operationId'] != operationId)
        .toList();
    await _save();
  }

  Future<void> markConflict(
    String operationId,
    Map<String, dynamic>? current,
  ) async {
    _data['pending'] = pendingOperations.map((operation) {
      if (operation['operationId'] != operationId) return operation;
      return {...operation, 'conflict': current ?? <String, dynamic>{}};
    }).toList();
    await _save();
  }

  Future<void> _save() {
    final write = _writes.then((_) => _writeAtomic(_file, jsonEncode(_data)));
    _writes = write.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return write;
  }

  /// Waits until all queued offline data writes have reached disk.
  Future<void> flushWrites() => _writes;

  static Future<void> _writeAtomic(File file, String contents) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(contents, flush: true);
    await temp.rename(file.path);
  }
}

class _SavedSessions {
  _SavedSessions(this.active, this.accounts);

  String? active;
  final Map<String, Map<String, dynamic>> accounts;
}
