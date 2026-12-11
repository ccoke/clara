import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/services.dart';

import 'share_models.dart';
import 'webdav_hls_status.dart';

class Timeline {
  const Timeline({
    required this.id,
    required this.name,
    this.role = '',
    this.startDate,
    this.createdAt,
    this.archived = false,
  });

  final String id;
  final String name;
  final String role;
  final DateTime? startDate;
  final DateTime? createdAt;
  final bool archived;

  DateTime? get countingStart => startDate ?? createdAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'role': role,
    'startDate': startDate?.toIso8601String(),
    'createdAt': createdAt?.millisecondsSinceEpoch,
    'archived': archived,
  };

  factory Timeline.fromJson(Map<String, dynamic> json) => Timeline(
    id: '${json['id'] ?? ''}',
    name: '${json['name'] ?? '未命名时间线'}',
    role: '${json['role'] ?? ''}',
    startDate: DateTime.tryParse('${json['startDate'] ?? ''}'),
    createdAt: switch (json['createdAt']) {
      final int value when value > 0 => DateTime.fromMillisecondsSinceEpoch(
        value,
      ),
      _ => null,
    },
    archived: json['archived'] == true,
  );
}

class CapsuleLocation {
  const CapsuleLocation(this.label, {this.latitude, this.longitude});

  final String label;
  final double? latitude;
  final double? longitude;

  String get coordinates => latitude == null || longitude == null
      ? ''
      : '${latitude!.toStringAsFixed(5)}, ${longitude!.toStringAsFixed(5)}';
  String get displayName => label.isEmpty ? coordinates : label;

  Map<String, dynamic> toJson() => {
    'label': label,
    'latitude': ?latitude,
    'longitude': ?longitude,
  };

  static CapsuleLocation? fromJson(Object? source) {
    if (source is! Map) return null;
    final label = (source['label'] as String? ?? '').trim();
    final lat = source['latitude'];
    final lon = source['longitude'];
    final coordinates =
        lat is num && lon is num && lat.abs() <= 90 && lon.abs() <= 180;
    if (!coordinates && label.isEmpty) return null;
    return CapsuleLocation(
      label,
      latitude: coordinates ? lat.toDouble() : null,
      longitude: coordinates ? lon.toDouble() : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CapsuleLocation &&
      label == other.label &&
      latitude == other.latitude &&
      longitude == other.longitude;

  @override
  int get hashCode => Object.hash(label, latitude, longitude);

  String get dedupKey => latitude != null && longitude != null
      ? '${(latitude! * 10000).round()},${(longitude! * 10000).round()}'
      : label.toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
}

class CapsulePage {
  const CapsulePage({
    required this.items,
    required this.total,
    required this.milestoneTotal,
    this.nextOffset,
  });

  final List<CapsuleItem> items;
  final int total;
  final int? milestoneTotal;
  final int? nextOffset;
}

class CapsuleItem {
  const CapsuleItem({
    required this.id,
    required this.timelineId,
    required this.title,
    required this.body,
    required this.eventDate,
    required this.milestone,
    this.location,
    this.authorId = '',
    this.createdAt,
    this.likes = 0,
    this.comments = 0,
    this.likedByMe = false,
    this.mediaIds = const [],
    this.version = 0,
    this.pendingSync = false,
    this.syncConflict = false,
    this.deleted = false,
    this.visibility = 'timeline',
  });

  final String id;
  final String timelineId;
  final String title;
  final String body;
  final DateTime? eventDate;
  final bool milestone;
  final CapsuleLocation? location;
  final String authorId;
  final int? createdAt;
  final int likes;
  final int comments;
  final bool likedByMe;
  final List<String> mediaIds;
  final int version;
  final bool pendingSync;
  final bool syncConflict;
  final bool deleted;
  final String visibility;

  Map<String, dynamic> toJson() => {
    'id': id,
    'timelineId': timelineId,
    'title': title,
    'body': body,
    'eventDate': eventDate?.toIso8601String(),
    'milestone': milestone,
    'location': location?.toJson(),
    'authorId': authorId,
    'createdAt': createdAt,
    'likes': likes,
    'comments': comments,
    'likedByMe': likedByMe,
    'visibility': visibility,
    'mediaIds': mediaIds,
    'version': version,
    'pendingSync': pendingSync,
    'syncConflict': syncConflict,
    'deleted': deleted,
  };

  factory CapsuleItem.fromJson(Map<String, dynamic> json) => CapsuleItem(
    id: '${json['id'] ?? ''}',
    timelineId: '${json['timelineId'] ?? ''}',
    title: '${json['title'] ?? '未命名胶囊'}',
    body: '${json['body'] ?? ''}',
    eventDate: DateTime.tryParse('${json['eventDate'] ?? ''}'),
    milestone: json['milestone'] == true,
    location: CapsuleLocation.fromJson(json['location']),
    authorId: '${json['authorId'] ?? ''}',
    createdAt: (json['createdAt'] as num?)?.toInt(),
    likes: (json['likes'] as num?)?.toInt() ?? 0,
    comments: (json['comments'] as num?)?.toInt() ?? 0,
    likedByMe: json['likedByMe'] == true,
    mediaIds: (json['mediaIds'] as List<dynamic>? ?? const [])
        .map((value) => value.toString())
        .toList(),
    version: (json['version'] as num?)?.toInt() ?? 0,
    pendingSync: json['pendingSync'] == true,
    syncConflict: json['syncConflict'] == true,
    deleted: json['deleted'] == true,
    visibility: '${json['visibility'] ?? 'timeline'}',
  );
}

class DAVImportProgress {
  const DAVImportProgress(
    this.phase, {
    this.receivedBytes = 0,
    this.totalBytes,
    this.bytesPerSecond = 0,
  });

  final String phase;
  final int receivedBytes;
  final int? totalBytes;
  final double bytesPerSecond;
}

class ClaraApiException extends HttpException {
  ClaraApiException(super.message, this.statusCode, this.data, {super.uri});

  final int statusCode;
  final Map<String, dynamic>? data;
}

typedef StickerFeed = ({
  List<Map<String, dynamic>> items,
  List<Map<String, dynamic>> recent,
});

class ClaraApi {
  ClaraApi({required String baseUrl, this.token})
    : baseUrl = _instanceBaseUrl(baseUrl);

  static String _instanceBaseUrl(String address) {
    final uri = Uri.tryParse(address.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const HttpException('请输入有效的实例地址');
    }
    final loopback = const {'127.0.0.1', '::1', 'localhost'}.contains(uri.host);
    if (uri.scheme != 'https' && !(uri.scheme == 'http' && loopback)) {
      throw const HttpException('请使用 HTTPS 实例地址，本机调试可使用 HTTP 回环地址');
    }
    final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    final apiPath = path.endsWith('/api/v1') ? path : '$path/api/v1';
    return uri.replace(path: apiPath).toString();
  }

  final String baseUrl;
  String? token;

  Map<String, String> get mediaHeaders => {
    if (token case final value?)
      HttpHeaders.authorizationHeader: 'Bearer $value',
  };

  Future<Map<String, dynamic>> preparePlayback(String mediaId) async {
    final result = await _request('POST', '/media/$mediaId/playback');
    return Map<String, dynamic>.from(result as Map);
  }

  Future<Map<String, dynamic>> playbackStatus(String mediaId) async {
    final result = await _request('GET', '/media/$mediaId/playback');
    return Map<String, dynamic>.from(result as Map);
  }

  Future<String> mediaContentType(String mediaId) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    try {
      final request = await client.openUrl(
        'HEAD',
        Uri.parse('$baseUrl/media/$mediaId'),
      );
      if (token != null) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      final response = await request.close();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>();
        throw ClaraApiException('无法读取素材', response.statusCode, null);
      }
      final type =
          response.headers.contentType?.mimeType ?? 'application/octet-stream';
      await response.drain<void>();
      return type;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> saveOriginalMediaToAlbum(
    String mediaId, {
    void Function(double)? onProgress,
  }) async {
    const album = MethodChannel('clara/local_gallery');
    const storage = MethodChannel('clara/storage');
    await album.invokeMethod<void>('requestSaveAccess');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    Directory? staging;
    try {
      final uri = Uri.parse(
        '$baseUrl/media/${Uri.encodeComponent(mediaId)}?download=1',
      );
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      mediaHeaders.forEach(request.headers.set);
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != HttpStatus.ok) {
        final message = switch (response.statusCode) {
          HttpStatus.unauthorized => '登录已失效，请重新登录后再保存。',
          HttpStatus.forbidden || HttpStatus.notFound => '原素材不可用或无权下载。',
          _ => '原素材下载失败（${response.statusCode}）。',
        };
        throw HttpException(message, uri: uri);
      }
      final type = response.headers.contentType;
      if (type == null || !{'image', 'video'}.contains(type.primaryType)) {
        throw const HttpException('此原素材格式无法保存到相册。');
      }
      final cachePath = await storage.invokeMethod<String>('getAppCacheDir');
      if (cachePath == null) throw const FileSystemException('无法访问下载缓存');
      staging = await Directory(cachePath).createTemp('clara-album-');
      final file = File('${staging.path}/original');
      final total =
          response.compressionState ==
              HttpClientResponseCompressionState.notCompressed
          ? response.contentLength
          : -1;
      var received = 0;
      var lastPercent = -1;
      final sink = file.openWrite();
      try {
        await sink.addStream(
          response.timeout(const Duration(seconds: 30)).map((chunk) {
            received += chunk.length;
            if (total > 0) {
              final percent = (received * 100 ~/ total).clamp(0, 100);
              if (lastPercent != percent) {
                lastPercent = percent;
                onProgress?.call(percent / 100);
              }
            }
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
      if (received == 0 || (total >= 0 && total != received)) {
        throw const HttpException('原素材下载不完整，请重试。');
      }
      onProgress?.call(1);
      await album.invokeMethod<void>('saveOriginal', {
        'path': file.path,
        'mimeType': type.mimeType,
        'name': _originalMediaFilename(response.headers) ?? 'Clara-$mediaId',
      });
    } finally {
      client.close(force: true);
      if (staging != null) {
        try {
          await staging.delete(recursive: true);
        } on FileSystemException {
          // Android can reclaim the cache if temporary cleanup fails.
        }
      }
    }
  }

  String? _originalMediaFilename(HttpHeaders headers) {
    final value = headers.value('content-disposition');
    if (value == null) return null;
    final params = HeaderValue.parse(value).parameters;
    final extended = params['filename*'];
    if (extended != null && extended.toLowerCase().startsWith("utf-8''")) {
      try {
        return Uri.decodeComponent(extended.substring(7));
      } on ArgumentError {
        return params['filename'];
      } on FormatException {
        return params['filename'];
      }
    }
    return params['filename'];
  }

  Future<dynamic> _request(String method, String path, {Object? body}) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    final uri = Uri.parse('$baseUrl$path');
    try {
      final request = await client.openUrl(method, uri);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (body != null) request.headers.contentType = ContentType.json;
      if (token != null) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      if (body != null) request.write(jsonEncode(body));
      return await _readJson(await request.close(), uri);
    } finally {
      client.close(force: true);
    }
  }

  Future<dynamic> _readJson(HttpClientResponse response, Uri uri) async {
    final text = await response.transform(utf8.decoder).join();
    final successful = response.statusCode >= 200 && response.statusCode < 300;
    dynamic decoded;
    if (text.isNotEmpty) {
      try {
        decoded = jsonDecode(text);
      } on FormatException {
        if (successful) rethrow;
      }
    }
    if (!successful) {
      final data = decoded is Map ? Map<String, dynamic>.from(decoded) : null;
      final message = data?['error'];
      throw ClaraApiException(
        message is String ? message : '请求失败（${response.statusCode}）',
        response.statusCode,
        data,
        uri: uri,
      );
    }
    return decoded;
  }

  Future<Map<String, dynamic>> instanceAdminJson(
    String method,
    String path, {
    Object? body,
  }) async {
    final result = await _request(method, '/admin$path', body: body);
    return result == null ? {} : Map<String, dynamic>.from(result as Map);
  }

  Future<void> uploadInstanceSticker({
    required String pack,
    required String name,
    required String alt,
    required File file,
  }) async {
    final size = await file.length();
    if (size == 0 || size > 1024 * 1024) {
      throw const HttpException('请选择不超过 1 MiB 的 JPG、PNG 或静态 WebP 图片。');
    }
    final extension = switch (file.path.toLowerCase().split('.').last) {
      'jpg' || 'jpeg' => 'jpeg',
      'webp' => 'webp',
      _ => 'png',
    };
    await _uploadStickerForm(
      '/stickers',
      [('packName', pack), ('name', name), ('altText', alt)],
      [(extension, await file.readAsBytes())],
    );
  }

  Future<void> uploadInstanceStickerBatch(
    String packId,
    List<({String name, String altText, Uint8List png})> stickers, {
    ({String id, int version})? replace,
  }) => _uploadStickerForm(
    '/sticker-packs/${Uri.encodeComponent(packId)}/stickers',
    [
      if (replace != null) ...[
        ('replaceId', replace.id),
        ('replaceVersion', '${replace.version}'),
      ],
      for (final sticker in stickers) ...[
        ('name', sticker.name),
        ('altText', sticker.altText),
      ],
    ],
    [for (final sticker in stickers) ('png', sticker.png)],
  );

  Future<void> _uploadStickerForm(
    String path,
    List<(String, String)> fields,
    List<(String, Uint8List)> files,
  ) async {
    final boundary = List.generate(
      24,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final uri = Uri.parse('$baseUrl/admin$path');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    try {
      final request = await client.postUrl(uri);
      request.followRedirects = false;
      mediaHeaders.forEach(request.headers.set);
      request.headers.contentType = ContentType(
        'multipart',
        'form-data',
        parameters: {'boundary': boundary},
      );
      final prefix = StringBuffer();
      for (final (key, value) in fields) {
        prefix.write(
          '--$boundary\r\n'
          'Content-Disposition: form-data; name="$key"\r\n'
          'Content-Type: text/plain; charset=utf-8\r\n\r\n'
          '$value\r\n',
        );
      }
      final opening = utf8.encode(prefix.toString());
      final parts = [
        for (final (extension, bytes) in files)
          (
            header: utf8.encode(
              '--$boundary\r\n'
              'Content-Disposition: form-data; name="file"; filename="sticker.$extension"\r\n'
              'Content-Type: image/$extension\r\n\r\n',
            ),
            bytes: bytes,
          ),
      ];
      const newline = [13, 10];
      final closing = utf8.encode('--$boundary--\r\n');
      var contentLength = opening.length + closing.length;
      for (final part in parts) {
        contentLength +=
            part.header.length + part.bytes.length + newline.length;
      }
      request.contentLength = contentLength;
      request.add(opening);
      for (final part in parts) {
        request.add(part.header);
        request.add(part.bytes);
        request.add(newline);
      }
      request.add(closing);
      await _readJson(await request.close(), uri);
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> downloadInstanceBackup(String id, String name) async {
    const storage = MethodChannel('clara/storage');
    final destination = await storage.invokeMethod<String>(
      'pickBackupDestination',
      {'name': name},
    );
    if (destination == null) return false;

    Directory? staging;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final uri = Uri.parse(
        '$baseUrl/admin/backups/${Uri.encodeComponent(id)}/download',
      );
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      mediaHeaders.forEach(request.headers.set);
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != HttpStatus.ok) {
        await _readJson(response, uri);
        throw HttpException('备份下载失败（${response.statusCode}）', uri: uri);
      }
      final cachePath = await storage.invokeMethod<String>('getAppCacheDir');
      if (cachePath == null) throw const FileSystemException('无法访问备份下载缓存');
      staging = await Directory(cachePath).createTemp('clara-backup-');
      final file = File('${staging.path}/download.tar.gz');
      final sink = file.openWrite();
      try {
        await sink.addStream(response.timeout(const Duration(seconds: 30)));
      } finally {
        await sink.close();
      }
      await storage.invokeMethod<void>('saveBackupFile', {
        'destination': destination,
        'path': file.path,
      });
      return true;
    } catch (_) {
      try {
        await storage.invokeMethod<void>('discardBackupDestination', {
          'destination': destination,
        });
      } on PlatformException {
        // The provider may have already removed the incomplete document.
      }
      rethrow;
    } finally {
      client.close(force: true);
      if (staging != null) {
        try {
          await staging.delete(recursive: true);
        } on FileSystemException {
          // Android can reclaim the cache if the file is already closed.
        }
      }
    }
  }

  Future<Map<String, dynamic>> instance() async =>
      Map<String, dynamic>.from(await _request('GET', '/instance') as Map);

  Future<Map<String, dynamic>> authCaptcha(
    String purpose,
  ) async => Map<String, dynamic>.from(
    await _request(
      'GET',
      '/auth/captcha?type=slider&width=280&height=155&sliderWidth=48&sliderHeight=48&purpose=$purpose',
    ) as Map,
  );

  Future<String> verifyAuthCaptcha({
    required String captchaId,
    required double target,
    required String purpose,
  }) async {
    final result = Map<String, dynamic>.from(
      await _request(
        'POST',
        '/auth/captcha/verify',
        body: {
          'captchaId': captchaId,
          'type': 'slider',
          'target': [target],
          'purpose': purpose,
        },
      ) as Map,
    );
    final data = Map<String, dynamic>.from(result['data'] as Map? ?? const {});
    if (result['success'] != true || data['authToken'] is! String) {
      throw const HttpException('验证未通过，请刷新滑块后重试');
    }
    return data['authToken'] as String;
  }

  Future<void> setup(String account, String password, String name) async {
    await _request(
      'POST',
      '/auth/setup',
      body: {'login': account, 'password': password, 'name': name},
    );
  }

  Future<Map<String, dynamic>> login(
    String account,
    String password,
    String captchaToken,
  ) async {
    final result = await _request(
      'POST',
      '/auth/login',
      body: {
        'login': account,
        'password': password,
        'client': 'app',
        'captchaToken': captchaToken,
      },
    ) as Map;
    token = '${result['token'] ?? ''}';
    if (token!.isEmpty || token == 'null') {
      throw const HttpException('登录响应缺少会话凭证');
    }
    return Map<String, dynamic>.from(result['user'] as Map);
  }

  Future<Map<String, dynamic>> me() async =>
      Map<String, dynamic>.from(await _request('GET', '/auth/me') as Map);

  Future<Map<String, dynamic>> updateProfile(String name) async =>
      Map<String, dynamic>.from(
        await _request('PATCH', '/auth/profile', body: {'name': name}) as Map,
      );

  Future<void> changePassword(String current, String next) async {
    await _request(
      'PATCH',
      '/auth/profile/password',
      body: {'currentPassword': current, 'newPassword': next},
    );
  }

  String avatarUrl(String userId, String version) =>
      '$baseUrl/auth/profile/avatar?user=${Uri.encodeQueryComponent(userId)}&v=${Uri.encodeQueryComponent(version)}';

  Future<Map<String, dynamic>> removeAvatar() async =>
      Map<String, dynamic>.from(
        await _request('DELETE', '/auth/profile/avatar') as Map,
      );

  Future<Map<String, dynamic>> updateAvatar(String path) async {
    final file = File(path);
    final length = await file.length();
    if (length > 5 * 1024 * 1024) {
      throw const HttpException('头像不能超过 5 MB');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    final uri = Uri.parse('$baseUrl/auth/profile/avatar');
    try {
      final request = await client.putUrl(uri);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      request.headers.contentType = ContentType.binary;
      request.contentLength = length;
      await request.addStream(file.openRead());
      return Map<String, dynamic>.from(
        await _readJson(await request.close(), uri) as Map,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> logout() async {
    await _request('POST', '/auth/logout');
    token = null;
  }

  Future<Map<String, dynamic>> register(
    String account,
    String password,
    String name,
    String inviteToken,
  ) async => Map<String, dynamic>.from(
    await _request(
      'POST',
      '/auth/register',
      body: {
        'login': account,
        'password': password,
        'name': name,
        if (inviteToken.isNotEmpty) 'inviteToken': inviteToken,
      },
    ) as Map,
  );

  Future<List<Timeline>> timelines() async =>
      _list(await _request('GET', '/timelines'), Timeline.fromJson);

  Future<Timeline> createTimeline(String name, DateTime startDate) async =>
      Timeline.fromJson(
        Map<String, dynamic>.from(
          await _request(
            'POST',
            '/timelines',
            body: {'name': name, 'startDate': _date(startDate)},
          ) as Map,
        ),
      );

  Future<void> updateTimeline(
    String id, {
    String? name,
    DateTime? startDate,
    bool? archived,
  }) async {
    await _request(
      'PATCH',
      '/timelines/$id',
      body: {
        'name': ?name,
        if (startDate case final value?) 'startDate': _date(value),
        'archived': ?archived,
      },
    );
  }

  Future<String> createInvitation(
    String timelineId, {
    String role = 'editor',
  }) async =>
      '${(await _request('POST', '/invitations', body: {'timelineId': timelineId, 'role': role}) as Map)['token']}';

  Future<List<Map<String, dynamic>>> timelineInvitations(
    String timelineId,
  ) async {
    final result = await _request(
      'GET',
      '/invitations?timelineId=${Uri.encodeQueryComponent(timelineId)}',
    ) as Map;
    return (result['items'] as List? ?? const [])
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<void> revokeInvitation(String token) async {
    await _request('DELETE', '/invitations/$token');
  }

  Future<List<Map<String, dynamic>>> timelineMembers(String timelineId) async {
    final result =
        await _request('GET', '/timelines/$timelineId/members') as Map;
    return (result['items'] as List? ?? const [])
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<void> updateTimelineMember(
    String timelineId,
    String memberId,
    String role,
  ) async {
    await _request(
      'PATCH',
      '/timelines/$timelineId/members/$memberId',
      body: {'role': role},
    );
  }

  Future<void> removeTimelineMember(String timelineId, String memberId) async {
    await _request('DELETE', '/timelines/$timelineId/members/$memberId');
  }

  Future<void> transferTimelineOwnership(
    String timelineId,
    String memberId,
  ) async {
    await _request('POST', '/timelines/$timelineId/members/$memberId/owner');
  }

  Future<void> deleteTimeline(String id, {required String confirmName}) async {
    await _request(
      'DELETE',
      '/timelines/$id',
      body: {'confirmName': confirmName},
    );
  }

  Future<Map<String, dynamic>> timelineAIPeople(String timelineId) async =>
      Map<String, dynamic>.from(
        await _request('GET', '/timelines/$timelineId/ai-people') as Map,
      );

  Future<void> bindTimelineAIPeople(
    String timelineId,
    List<int> personIds,
  ) async {
    await _request(
      'PUT',
      '/timelines/$timelineId/ai-people',
      body: {'personIds': personIds},
    );
  }

  Future<List<CapsuleItem>> capsules(
    String timelineId, {
    bool includeDeleted = false,
  }) async => _list(
    await _request(
      'GET',
      '/capsules?timelineId=${Uri.encodeQueryComponent(timelineId)}${includeDeleted ? '&includeDeleted=true' : ''}',
    ),
    CapsuleItem.fromJson,
  );

  Future<List<CapsuleItem>> trashedCapsules(String timelineId) async => _list(
    await _request(
      'GET',
      '/capsules?timelineId=${Uri.encodeQueryComponent(timelineId)}&trash=true',
    ),
    CapsuleItem.fromJson,
  );

  Future<CapsulePage> capsulePage(
    String timelineId, {
    int offset = 0,
    bool milestones = false,
  }) async {
    const limit = 24;
    final result = await _request(
      'GET',
      '/capsules?timelineId=${Uri.encodeQueryComponent(timelineId)}'
          '&limit=$limit&offset=$offset'
          '${milestones ? '&milestones=true' : ''}',
    );
    if (result is List) {
      // Legacy instances return a whole list even when a page was requested.
      final items = _list(
        result,
        CapsuleItem.fromJson,
      ).where((item) => !milestones || item.milestone).toList();
      return CapsulePage(
        items: items.skip(offset).take(limit).toList(),
        total: items.length,
        milestoneTotal: items.where((item) => item.milestone).length,
        nextOffset: offset + limit < items.length ? offset + limit : null,
      );
    }
    final data = result as Map;
    final items = _list(data['items'], CapsuleItem.fromJson);
    final next = (data['nextOffset'] as num?)?.toInt();
    return CapsulePage(
      items: items,
      total: (data['total'] as num?)?.toInt() ?? items.length,
      milestoneTotal: (data['milestoneTotal'] as num?)?.toInt(),
      nextOffset: next != null && next > offset ? next : null,
    );
  }

  Future<Map<String, dynamic>> cachedCapsuleChanges(
    String timelineId,
    int since, {
    required bool metadataOnly,
  }) async => Map<String, dynamic>.from(
    await _request(
      'GET',
      '/sync/changes?timelineId=${Uri.encodeQueryComponent(timelineId)}&since=$since'
          '${metadataOnly ? '&metadataOnly=true' : ''}',
    ) as Map,
  );

  Future<Map<String, dynamic>> searchCapsules(
    String timelineId,
    String query, {
    int limit = 30,
    int offset = 0,
  }) async => Map<String, dynamic>.from(
    await _request(
      'GET',
      '/search?timelineId=${Uri.encodeQueryComponent(timelineId)}&q=${Uri.encodeQueryComponent(query)}&limit=$limit&offset=$offset',
    ) as Map,
  );

  Future<List<CapsuleLocation>> recentCapsuleLocations(
    String timelineId,
  ) async {
    final result = await _request(
      'GET',
      '/timelines/${Uri.encodeComponent(timelineId)}/recent-locations',
    ) as Map;
    return (result['items'] as List)
        .map(CapsuleLocation.fromJson)
        .whereType<CapsuleLocation>()
        .toList();
  }

  Future<CapsuleItem> createCapsule({
    required String timelineId,
    required String title,
    required String body,
    required DateTime eventDate,
    bool milestone = false,
    CapsuleLocation? location,
    List<String> mediaIds = const [],
  }) async {
    final op = createCapsuleOperation(
      timelineId: timelineId,
      title: title,
      body: body,
      eventDate: eventDate,
      milestone: milestone,
      location: location,
      mediaIds: mediaIds,
    );
    await applySyncOperation(op);
    return CapsuleItem.fromJson(
      Map<String, dynamic>.from(op['capsule'] as Map)..['version'] = 1,
    );
  }

  Map<String, dynamic> createCapsuleOperation({
    required String timelineId,
    required String title,
    required String body,
    required DateTime eventDate,
    bool milestone = false,
    CapsuleLocation? location,
    List<String> mediaIds = const [],
  }) {
    return saveCapsuleOperation(
      timelineId: timelineId,
      title: title,
      body: body,
      eventDate: eventDate,
      milestone: milestone,
      location: location,
      mediaIds: mediaIds,
    );
  }

  Map<String, dynamic> saveCapsuleOperation({
    required String timelineId,
    required String title,
    required String body,
    required DateTime eventDate,
    String? capsuleId,
    int baseVersion = 0,
    bool milestone = false,
    CapsuleLocation? location,
    String visibility = 'timeline',
    bool clearLocation = false,
    List<String> mediaIds = const [],
  }) {
    final id =
        capsuleId ??
        'local-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';
    final op = {
      'operationId':
          'op-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}',
      'kind': 'save_capsule',
      'timelineId': timelineId,
      'capsuleId': id,
      'baseVersion': baseVersion,
      if (clearLocation) 'clearLocation': true,
      'capsule': {
        'id': id,
        'timelineId': timelineId,
        'title': title,
        'body': body,
        'eventDate': _date(eventDate),
        'milestone': milestone,
        if (location != null || clearLocation) 'location': location?.toJson(),
        if (capsuleId == null)
          'createdAt': DateTime.now().millisecondsSinceEpoch,
        'visibility': visibility,
        'mediaIds': mediaIds,
      },
    };
    return op;
  }

  Future<Map<String, dynamic>> applySyncOperation(
    Map<String, dynamic> operation,
  ) async => Map<String, dynamic>.from(
    await _request('POST', '/sync/operations', body: operation) as Map,
  );

  Map<String, dynamic> capsuleLifecycleOperation(
    String kind,
    CapsuleItem item,
  ) => {
    'operationId':
        'op-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}',
    'kind': kind,
    'timelineId': item.timelineId,
    'capsuleId': item.id,
    'baseVersion': item.version,
    'capsule': {'id': item.id, 'timelineId': item.timelineId},
  };

  Future<Map<String, dynamic>> syncChanges(
    String timelineId,
    int since,
  ) async => Map<String, dynamic>.from(
    await _request(
      'GET',
      '/sync/changes?timelineId=${Uri.encodeQueryComponent(timelineId)}&since=$since&includeEngagement=true',
    ) as Map,
  );

  Future<bool> setLike(String capsuleId, bool liked) async {
    final result = await _request(
      liked ? 'PUT' : 'DELETE',
      '/capsules/$capsuleId/like',
    );
    return result is Map && result['likedByMe'] == true;
  }

  Future<bool> like(String capsuleId, {bool liked = true}) =>
      setLike(capsuleId, liked);

  Future<CapsuleItem> capsule(String capsuleId) async => CapsuleItem.fromJson(
    Map<String, dynamic>.from(
      await _request('GET', '/capsules/$capsuleId') as Map,
    ),
  );

  Future<List<Map<String, dynamic>>> capsuleMentionMembers(
    String capsuleId,
  ) async {
    final result = await _request(
      'GET',
      '/capsules/${Uri.encodeComponent(capsuleId)}/mention-members',
    ) as Map;
    return _mapList(result['items']);
  }

  Future<List<Map<String, dynamic>>> comments(String capsuleId) async {
    final result =
        await _request('GET', '/capsules/$capsuleId/comments') as Map;
    return _mapList(result['items']);
  }

  Future<void> deleteComment(String capsuleId, String commentId) async {
    await _request(
      'DELETE',
      '/capsules/${Uri.encodeComponent(capsuleId)}/comments/${Uri.encodeComponent(commentId)}',
    );
  }

  Future<void> comment(
    String capsuleId,
    String body, {
    String? parentId,
    List<String> mentionIds = const [],
    List<String> mediaIds = const [],
  }) async => _request(
    'POST',
    '/capsules/$capsuleId/comments',
    body: {
      'body': body,
      'parentId': ?parentId,
      'mentionIds': mentionIds,
      'mediaIds': mediaIds,
    },
  );

  Future<List<Map<String, dynamic>>> stickers() async =>
      (await stickerFeed()).items;

  Future<StickerFeed> stickerFeed() async {
    final result = await _request('GET', '/stickers') as Map;
    return (
      items: _mapList(result['items']),
      recent: _mapList(result['recent']),
    );
  }

  Future<void> commentSticker(
    String capsuleId,
    Map<String, dynamic> sticker, {
    String? parentId,
    String body = '',
    List<String> mentionIds = const [],
    List<String> mediaIds = const [],
  }) async => _request(
    'POST',
    '/capsules/$capsuleId/comments',
    body: {
      'body': body,
      'parentId': ?parentId,
      'stickerId': sticker['id'],
      'stickerVersion': sticker['version'],
      'mentionIds': mentionIds,
      'mediaIds': mediaIds,
    },
  );

  Uri mediaImage(String id) =>
      Uri.parse('$baseUrl/media/${Uri.encodeComponent(id)}');

  Uri stickerImage(String id, int version) =>
      Uri.parse('$baseUrl/stickers/${Uri.encodeComponent(id)}/$version/image');

  Future<List<Map<String, dynamic>>> notifications() async =>
      _mapList(await _request('GET', '/notifications'));

  Future<void> setNotificationCommentLike(String id, bool liked) async =>
      _request(
        liked ? 'PUT' : 'DELETE',
        '/notifications/${Uri.encodeComponent(id)}/comment-like',
      );

  Future<void> markNotificationsRead() async =>
      _request('PATCH', '/notifications', body: {'read': true});

  Future<void> markNotificationRead(String id) async =>
      _request('PATCH', '/notifications/${Uri.encodeComponent(id)}');

  Future<List<ShareCollection>> shares() async =>
      _list(await _request('GET', '/shares'), ShareCollection.fromJson);

  Future<ShareCollection> share(String shareId) async =>
      ShareCollection.fromJson(
        await _request('GET', '/shares/${Uri.encodeComponent(shareId)}')
            as Map<String, dynamic>,
      );

  Future<({bool permanent, bool generatePassword})> shareLinkOptions() async {
    try {
      final result = await _request('GET', '/shares/options') as Map;
      return (
        permanent: result['permanent'] == true,
        generatePassword: result['generatePassword'] == true,
      );
    } on ClaraApiException catch (error) {
      if (error.statusCode != 404) rethrow;
      return (permanent: false, generatePassword: false);
    }
  }

  Future<List<ShareCapsule>> eligibleShareCapsules() async =>
      _list(await _request('GET', '/shares/eligible'), ShareCapsule.fromJson);

  Future<List<SharedCapsuleMedia>> capsuleSharedMedia(String capsuleId) async {
    final result = await _request(
      'GET',
      '/capsules/${Uri.encodeComponent(capsuleId)}/shared-media',
    ) as Map;
    return _list(result['collections'], SharedCapsuleMedia.fromJson);
  }

  Future<ShareCollection> createShare({
    required String name,
    required List<String> capsuleIds,
    int expiresInDays = 30,
    bool generatePassword = false,
    Map<String, List<String>>? mediaSelections,
  }) async => ShareCollection.fromJson(
    await _request(
      'POST',
      '/shares',
      body: {
        'name': name,
        'capsuleIds': capsuleIds,
        'expiresInDays': expiresInDays,
        if (generatePassword) 'generatePassword': true,
        'mediaSelections': ?mediaSelections,
      },
    ) as Map<String, dynamic>,
  );

  Future<ShareCollection> updateShare(
    String shareId, {
    String? name,
    List<String> addCapsuleIds = const [],
    List<String> removeCapsuleIds = const [],
    Map<String, List<String>>? mediaSelections,
  }) async => ShareCollection.fromJson(
    await _request(
      'PATCH',
      '/shares/${Uri.encodeComponent(shareId)}',
      body: {
        'name': ?name,
        'mediaSelections': ?mediaSelections,
        if (addCapsuleIds.isNotEmpty) 'addCapsuleIds': addCapsuleIds,
        if (removeCapsuleIds.isNotEmpty) 'removeCapsuleIds': removeCapsuleIds,
      },
    ) as Map<String, dynamic>,
  );

  Future<ShareCollection> renewShare(
    String shareId, {
    int expiresInDays = 30,
  }) async => ShareCollection.fromJson(
    await _request(
      'POST',
      '/shares/${Uri.encodeComponent(shareId)}/renew',
      body: {'expiresInDays': expiresInDays},
    ) as Map<String, dynamic>,
  );

  Future<ShareCollection> revokeShare(String shareId) async =>
      ShareCollection.fromJson(
        await _request('DELETE', '/shares/${Uri.encodeComponent(shareId)}')
            as Map<String, dynamic>,
      );

  Future<Map<String, dynamic>> shareStatistics(
    String shareId, {
    int days = 30,
  }) async => Map<String, dynamic>.from(
    await _request('GET', '/shares/$shareId/stats?days=$days') as Map,
  );

  Future<void> setShareStatistics(String shareId, bool enabled) async =>
      _request('PATCH', '/shares/$shareId/stats', body: {'enabled': enabled});

  String newUploadId() =>
      'local-media-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';

  Future<String> uploadFile(
    String path, {
    String? uploadId,
    void Function(int confirmed, int total)? onProgress,
    Future<void>? cancelled,
  }) async {
    final stableUploadId = uploadId?.isNotEmpty == true
        ? uploadId!
        : newUploadId();
    final file = File(path);
    final name = file.uri.pathSegments.last.replaceAll('"', '');
    final size = await file.length();
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    var active = true;
    cancelled?.then((_) {
      if (active) client.close(force: true);
    });
    Future<Map<String, dynamic>> send(
      String method,
      String suffix, {
      Object? body,
      List<int>? bytes,
      String? contentRange,
    }) async {
      final request = await client.openUrl(
        method,
        Uri.parse('$baseUrl/media/uploads$suffix'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      if (bytes != null) {
        request.headers.contentType = ContentType.binary;
        request.headers.contentLength = bytes.length;
        request.headers.set('Content-Range', contentRange!);
        request.add(bytes);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 60),
      );
      final text = await utf8.decoder
          .bind(response.timeout(const Duration(seconds: 15)))
          .join();
      final decoded = jsonDecode(text.isEmpty ? '{}' : text);
      final result = Map<String, dynamic>.from(decoded as Map);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ClaraApiException(
          '${result['error'] ?? '素材上传失败'}',
          response.statusCode,
          result,
        );
      }
      return result;
    }

    try {
      var session = await send(
        'POST',
        '',
        body: {'uploadId': stableUploadId, 'name': name, 'size': size},
      );
      if (session['status'] == 'stored') {
        final storedId = session['id'];
        if (session['size'] != size ||
            storedId is! String ||
            storedId.isEmpty) {
          throw const FormatException('服务端返回的素材记录无效');
        }
        onProgress?.call(size, size);
        return storedId;
      }
      session = await send('GET', '/${Uri.encodeComponent(stableUploadId)}');
      var offset = (session['offset'] as num).toInt();
      if (session['size'] != size || offset < 0 || offset > size) {
        throw const FormatException('服务端上传偏移超出文件大小');
      }
      onProgress?.call(offset, size);
      const chunkSize = 4 * 1024 * 1024;
      final input = await file.open(mode: FileMode.read);
      try {
        while (offset < size) {
          await input.setPosition(offset);
          final bytes = await input.read((size - offset).clamp(1, chunkSize));
          if (bytes.isEmpty) {
            throw const FileSystemException('本地素材在上传时发生变化');
          }
          final end = offset + bytes.length - 1;
          session = await send(
            'PUT',
            '/${Uri.encodeComponent(stableUploadId)}',
            bytes: bytes,
            contentRange: 'bytes $offset-$end/$size',
          );
          final nextOffset = (session['offset'] as num).toInt();
          if (nextOffset != end + 1) {
            throw const FormatException('服务端返回了无效的上传进度');
          }
          offset = nextOffset;
          onProgress?.call(offset, size);
        }
      } finally {
        await input.close();
      }
      final mediaId = session['id'];
      if (mediaId == null) {
        session = await send('GET', '/${Uri.encodeComponent(stableUploadId)}');
      }
      final storedId = session['id'];
      if (storedId is! String || storedId.isEmpty) {
        throw const FormatException('服务端未确认素材已保存');
      }
      return storedId;
    } finally {
      active = false;
      client.close(force: true);
    }
  }

  Future<List<Map<String, dynamic>>> webDAVSources() async =>
      _mapList(await _request('GET', '/media-sources/webdav'));

  Future<List<Map<String, dynamic>>> browseWebDAV(
    String sourceId,
    String path,
  ) async => _mapList(
    await _request(
      'GET',
      '/media-sources/webdav/${Uri.encodeComponent(sourceId)}/browse${path.isEmpty ? '' : '/${Uri.encodeComponent(path)}'}',
    ),
  );

  Future<
    ({
      List<Map<String, dynamic>> items,
      int? nextOffset,
      bool indexing,
      bool indexError,
    })
  >
  searchWebDAV(
    String sourceId,
    String query, {
    int offset = 0,
    DateTime? date,
  }) async {
    final params = Uri(
      queryParameters: {
        'q': query,
        'offset': '$offset',
        'limit': '60',
        if (date != null) ...{
          'date': date.toIso8601String().split('T').first,
          'tzOffset':
              '${DateTime(date.year, date.month, date.day).timeZoneOffset.inMinutes}',
        },
      },
    ).query;
    final result = await _request(
      'GET',
      '/media-sources/webdav/${Uri.encodeComponent(sourceId)}/search?$params',
    ) as Map;
    return (
      items: _mapList(result),
      nextOffset: (result['nextOffset'] as num?)?.toInt(),
      indexing: result['indexing'] == true,
      indexError: result['indexError'] == true,
    );
  }

  Uri? webDAVThumbnailUri(String? path) {
    const versionPrefix = '/api/v1';
    if (path == null ||
        !path.startsWith('$versionPrefix/media-sources/webdav-preview/')) {
      return null;
    }
    return Uri.tryParse('$baseUrl${path.substring(versionPrefix.length)}');
  }

  Uri webDAVOriginalUri(String sourceId, String path) => Uri.parse(
    '$baseUrl/media-sources/webdav-original/${Uri.encodeComponent(sourceId)}',
  ).replace(queryParameters: {'path': path});

  String _webDAVHlsPath(String sourceId) =>
      '/media-sources/webdav-hls/${Uri.encodeComponent(sourceId)}';

  Future<WebDavHlsStatus> webDAVHlsStatus(
    String sourceId,
    String path, {
    bool start = false,
  }) async {
    final result = await _request(
      start ? 'POST' : 'GET',
      '${_webDAVHlsPath(sourceId)}?path=${Uri.encodeQueryComponent(path)}',
    );
    return WebDavHlsStatus.fromJson(Map<String, dynamic>.from(result as Map));
  }

  Future<List<WebDavHlsStatus>> webDAVHlsStatuses(
    String sourceId,
    List<String> paths,
  ) async {
    final result = await _request(
      'POST',
      '${_webDAVHlsPath(sourceId)}/status',
      body: {'paths': paths},
    );
    return _mapList(result).map(WebDavHlsStatus.fromJson).toList();
  }

  Future<List<WebDavHlsStatus>> webDAVHlsRecords(String sourceId) async {
    final result = await instanceAdminJson(
      'GET',
      '/integrations/webdav-hls/${Uri.encodeComponent(sourceId)}',
    );
    return _mapList(result).map(WebDavHlsStatus.fromJson).toList();
  }

  Future<WebDavHlsBatch?> webDAVHlsBatch(
    String sourceId, {
    String? action,
    String? batchId,
  }) async {
    final result = await instanceAdminJson(
      action == null ? 'GET' : 'POST',
      '/integrations/webdav-hls/${Uri.encodeComponent(sourceId)}/batch',
      body: action == null ? null : {'action': action, 'batchId': ?batchId},
    );
    final batch = result['batch'];
    return batch is Map<String, dynamic> ? WebDavHlsBatch(batch) : null;
  }

  Uri? webDAVHlsPlaylist(String sourceId, WebDavHlsStatus status) {
    final version = status.version;
    if (version == null || !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(version)) {
      return null;
    }
    final path = '${_webDAVHlsPath(sourceId)}/assets/$version/master.m3u8';
    return status.playlistUrl == '/api/v1$path'
        ? Uri.parse('$baseUrl$path')
        : null;
  }

  Uri webDAVVideoPreviewUri(String sourceId, String path) => Uri.parse(
    '$baseUrl/media-sources/webdav-video-preview/${Uri.encodeComponent(sourceId)}',
  ).replace(queryParameters: {'path': path});

  Future<Uint8List?> loadWebDAVThumbnail(String sourceId, String path) async {
    final uri = Uri.parse(
      '$baseUrl/media-sources/webdav-preview/${Uri.encodeComponent(sourceId)}',
    ).replace(queryParameters: {'path': path, 'generate': '1'});
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    Timer? deadline;
    try {
      deadline = Timer(
        const Duration(seconds: 15),
        () => client.close(force: true),
      );
      final request = await client.getUrl(uri);
      mediaHeaders.forEach(request.headers.set);
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok ||
          response.headers.contentType?.mimeType != 'image/jpeg') {
        return null;
      }
      const limit = 2 * 1024 * 1024;
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (bytes.length + chunk.length > limit) return null;
        bytes.add(chunk);
      }
      return bytes.takeBytes();
    } on IOException {
      return null;
    } finally {
      deadline?.cancel();
      client.close(force: true);
    }
  }

  Future<List<Map<String, dynamic>>> importWebDAV({
    required String sourceId,
    required String timelineId,
    required List<String> paths,
    void Function(DAVImportProgress)? onProgress,
    Future<void>? cancelled,
  }) => _importDAV(
    '/media-sources/webdav/${Uri.encodeComponent(sourceId)}/import',
    {'timelineId': timelineId, 'paths': paths},
    onProgress: onProgress,
    cancelled: cancelled,
  );

  Future<List<Map<String, dynamic>>> aiAlbumPeople(
    String timelineId,
  ) async => _mapList(
    await _request(
      'GET',
      '/media-sources/ai-album/people?timelineId=${Uri.encodeQueryComponent(timelineId)}',
    ),
  );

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
    final query = Uri(
      queryParameters: {
        'timelineId': timelineId,
        'personId': '$personId',
        if (date != null) 'date': date.toIso8601String().split('T').first,
        'kind': kind,
        'offset': '$offset',
        'limit': '60',
      },
    ).query;
    final result = await _request(
      'GET',
      '/media-sources/ai-album/media?$query',
    ) as Map<String, dynamic>;
    return (
      items: _mapList(result),
      source: result['source'] as Map<String, dynamic>? ?? const {},
      nextOffset: (result['nextOffset'] as num?)?.toInt(),
    );
  }

  Future<List<Map<String, dynamic>>> importAIAlbum({
    required String timelineId,
    required int personId,
    required List<String> mediaIds,
    void Function(DAVImportProgress)? onProgress,
    Future<void>? cancelled,
  }) => _importDAV(
    '/media-sources/ai-album/import',
    {'timelineId': timelineId, 'personId': personId, 'mediaIds': mediaIds},
    onProgress: onProgress,
    cancelled: cancelled,
  );

  Future<List<Map<String, dynamic>>> _importDAV(
    String path,
    Map<String, Object> body, {
    void Function(DAVImportProgress)? onProgress,
    Future<void>? cancelled,
  }) async {
    if (onProgress == null && cancelled == null) {
      return _mapList(await _request('POST', path, body: body));
    }
    final uri = Uri.parse('$baseUrl$path');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    final deadline = Timer(
      const Duration(minutes: 16),
      () => client.close(force: true),
    );
    if (cancelled != null) {
      unawaited(cancelled.then((_) => client.close(force: true)));
    }
    try {
      final request = await client.postUrl(uri);
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/x-ndjson, application/json',
      );
      mediaHeaders.forEach(request.headers.set);
      request.write(jsonEncode(body));
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok ||
          response.headers.contentType?.mimeType != 'application/x-ndjson') {
        return _mapList(await _readJson(response, uri));
      }
      await for (final line
          in response.transform(utf8.decoder).transform(const LineSplitter())) {
        final data = jsonDecode(line);
        if (data is! Map<String, dynamic>) continue;
        final phase = data['phase'];
        if (phase == 'finished') {
          final status = (data['status'] as num?)?.toInt() ?? 502;
          if (status < 200 || status >= 300) {
            throw ClaraApiException(
              data['error']?.toString() ?? '无法导入素材',
              status,
              data,
              uri: uri,
            );
          }
          return _mapList(data);
        }
        if (phase != 'waiting' &&
            phase != 'transferring' &&
            phase != 'saving') {
          continue;
        }
        final total = (data['totalBytes'] as num?)?.toInt();
        onProgress?.call(
          DAVImportProgress(
            phase as String,
            receivedBytes: (data['receivedBytes'] as num?)?.toInt() ?? 0,
            totalBytes: total != null && total > 0 ? total : null,
            bytesPerSecond: (data['bytesPerSecond'] as num?)?.toDouble() ?? 0,
          ),
        );
      }
      throw ClaraApiException('导入连接已中断', 502, null, uri: uri);
    } on ClaraApiException {
      rethrow;
    } on IOException {
      throw ClaraApiException('导入连接已中断', 502, null, uri: uri);
    } finally {
      deadline.cancel();
      client.close(force: true);
    }
  }

  Future<void> checkCopyConfigured() async {
    await _request('GET', '/ai/copy/tasks');
  }

  Future<String> generateCopy(
    String contextText, {
    String tone = '',
    List<String> mediaIds = const [],
  }) async {
    final accepted = await _request(
      'POST',
      '/ai/copy/tasks',
      body: {
        'context': contextText,
        'tone': tone,
        if (mediaIds.isNotEmpty) 'mediaIds': mediaIds,
      },
    ) as Map;
    final taskId = '${accepted['id'] ?? ''}';
    if (taskId.isEmpty) throw const HttpException('AI 任务未返回任务编号');
    for (var attempt = 0; attempt < 120; attempt++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final task = await _request(
        'GET',
        '/ai/copy/tasks/${Uri.encodeComponent(taskId)}',
      ) as Map;
      switch ('${task['status']}') {
        case 'succeeded':
          final result = task['result'];
          if (result is Map) return '${result['text'] ?? ''}';
          throw const HttpException('AI 任务完成，但没有返回文案');
        case 'failed':
        case 'cancelled':
          throw HttpException('${task['error'] ?? 'AI 文案任务未完成'}');
      }
    }
    throw const HttpException('AI 文案仍在处理中，可稍后重试。');
  }

  List<T> _list<T>(dynamic result, T Function(Map<String, dynamic>) parse) {
    final items = result is Map ? result['items'] : result;
    if (items is! List) return const [];
    return items
        .whereType<Map>()
        .map((value) => parse(Map<String, dynamic>.from(value)))
        .toList();
  }

  List<Map<String, dynamic>> _mapList(dynamic result) {
    final items = result is Map ? result['items'] : result;
    if (items is! List) return const [];
    return items
        .whereType<Map>()
        .map((value) => Map<String, dynamic>.from(value))
        .toList();
  }

  String _date(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';
}
