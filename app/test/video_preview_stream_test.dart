import 'dart:io';

import 'package:clara_app/video_preview_stream.dart';
import 'package:clara_app/video_segment_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'WebDAV reauthorizes playlists and reuses startup segments across opens',
    () async {
      const prefix =
          '/family/api/v1/media-sources/webdav-hls/nas/assets/revision';
      const master = '$prefix/master.m3u8';
      const variant = '$prefix/v0/media.m3u8';
      const segment = '$prefix/v0/segment-00000.m4s';
      final disk = await Directory.systemTemp.createTemp(
        'clara-webdav-hls-test',
      );
      addTearDown(() => disk.delete(recursive: true));
      final cache = VideoSegmentCache(directory: () async => disk);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final remote = Uri.parse('http://127.0.0.1:${server.port}');
      final requests = <(String, String?)>[];
      server.listen((request) async {
        final path = request.uri.path;
        final auth = request.headers.value(HttpHeaders.authorizationHeader);
        requests.add((path, auth));
        final response = request.response;
        if (auth != 'Bearer valid') {
          response.statusCode = HttpStatus.unauthorized;
        } else if (path == master) {
          response.write('#EXTM3U\nv0/media.m3u8\n');
        } else if (path == variant) {
          response.write(
            '#EXTM3U\n#EXT-X-MAP:URI="init_0.mp4"\nsegment-00000.m4s\n',
          );
        } else if (path == segment) {
          response
            ..contentLength = 4
            ..write('ABCD');
        }
        await response.close();
      });

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<(int, String)> get(Uri uri) async {
        final response = await (await client.getUrl(uri)).close();
        return (
          response.statusCode,
          await const SystemEncoding().decoder.bind(response).join(),
        );
      }

      Future<void> open(String token) async {
        final stream = VideoPreviewStream(
          remote.resolve(
            '/family/api/v1/media-sources/webdav-original/nas?path=clip.mov',
          ),
          {'Authorization': 'Bearer $token'},
          cacheScope: 'same-person',
          cache: cache,
        );
        await stream.start();
        try {
          final local = stream.authenticatedWebDavPreview(
            remote.resolve(master),
            version: 'revision',
          );
          final (status, masterBody) = await get(local);
          if (token == 'invalid') {
            expect(status, HttpStatus.unauthorized);
            final guess = local.resolve(
              '$segment?token=${local.queryParameters['token']}',
            );
            expect((await get(guess)).$1, HttpStatus.unauthorized);
            return;
          }
          expect(status, HttpStatus.ok);
          final variantUrl = local.resolve(masterBody.split('\n')[1]);
          expect(variantUrl.path, variant);
          final (variantStatus, children) = await get(variantUrl);
          expect(variantStatus, HttpStatus.ok);
          expect(children, contains('URI="$prefix/v0/init_0.mp4?token='));
          expect(await get(local.resolve(children.split('\n')[2])), (
            200,
            'ABCD',
          ));
        } finally {
          stream.close();
        }
      }

      await open('valid');
      expect(await cache.sizeBytes(), 4);
      await open('valid');
      expect(requests.where((hit) => hit.$1 == segment).length, 1);
      expect(requests.where((hit) => hit.$1 == master).length, 2);
      await open('invalid');
      expect(requests.last, (segment, 'Bearer invalid'));
    },
  );

  test('reopening authenticates again and reuses startup bytes only within the same media version and account', () async {
    const media = '/api/v1/media/video-1';
    const master = '$media/hls/master.m3u8';
    const variant = '$media/hls/v1/media.m3u8';
    const init = '$media/hls/v1/init_1.mp4';
    const first = '$media/hls/v1/segment-00000.m4s';
    const later = '$media/hls/v1/segment-00002.m4s';
    final disk = await Directory.systemTemp.createTemp(
      'clara-video-cache-test',
    );
    addTearDown(() => disk.delete(recursive: true));
    final cache = VideoSegmentCache(directory: () async => disk);
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final remote = Uri.parse('http://127.0.0.1:${upstream.port}');
    final requests = <(String, String)>[];
    upstream.listen((request) async {
      final path = request.uri.path;
      final token = request.uri.queryParameters['token']!;
      requests.add((path, token));
      final response = request.response;
      if (token == 'revoked') {
        response.statusCode = HttpStatus.notFound;
      } else if (path == master) {
        response.write('#EXTM3U\n$variant?token=$token\n');
      } else if (path == variant) {
        response.write(
          '#EXTM3U\n#EXT-X-MAP:URI="$init?token=$token"\n$first?token=$token\n',
        );
      } else {
        final content = path == init ? 'init' : 'ABCD';
        response.contentLength = content.length;
        response.write(content);
      }
      await response.close();
    });

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<(int, String)> read(Uri uri, {String? range}) async {
      final request = await client.getUrl(uri);
      if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
      final response = await request.close();
      return (
        response.statusCode,
        await SystemEncoding().decoder.bind(response).join(),
      );
    }

    Future<void> open(String token, String version, String account) async {
      final stream = VideoPreviewStream(
        remote.resolve(media),
        {},
        cache: cache,
        cacheScope: account,
      );
      try {
        await stream.start();
        final local = stream.preview(
          remote.resolve('$master?token=$token'),
          mediaVersion: version,
          expiresAt:
              DateTime.now()
                  .add(const Duration(minutes: 1))
                  .millisecondsSinceEpoch ~/
              1000,
        );
        final localToken = local.queryParameters['token'];
        expect(localToken, isNot(token));
        final (status, manifest) = await read(local);
        if (token == 'revoked') {
          expect(status, 404);
          expect(
            (await read(local.resolve('$first?token=$localToken'))).$1,
            404,
          );
          return;
        }
        expect(status, 200);
        expect(manifest, contains('$variant?token=$localToken'));
        final (_, rendition) = await read(
          local.resolve('$variant?token=$localToken'),
        );
        expect(rendition, contains('URI="$init?token=$localToken"'));
        expect(await read(local.resolve('$init?token=$localToken')), (
          200,
          'init',
        ));
        expect(await read(local.resolve('$first?token=$localToken')), (
          200,
          'ABCD',
        ));
        expect(await read(local.resolve('$later?token=$localToken')), (
          200,
          'ABCD',
        ));
        if (token == 'second') {
          expect(
            await read(
              local.resolve('$first?token=$localToken'),
              range: 'bytes=1-2',
            ),
            (206, 'BC'),
          );
          expect((await read(local.resolve('$first?token=$token'))).$1, 404);
        }
      } finally {
        stream.close();
      }
    }

    await open('first', 'v1', 'account-1');
    expect(await cache.sizeBytes(), 8);
    await open('second', 'v1', 'account-1');
    expect(requests.where((hit) => hit.$2 == 'second').map((hit) => hit.$1), [
      master,
      variant,
      later,
    ]);
    await open('revoked', 'v1', 'account-1');
    await open('new-version', 'v2', 'account-1');
    await open('other-account', 'v1', 'account-2');
    await cache.clear();
    expect(await cache.sizeBytes(), 0);
    await open('after-clear', 'v1', 'account-1');
    for (final token in ['new-version', 'other-account', 'after-clear']) {
      expect(
        requests.where((hit) => hit.$2 == token).map((hit) => hit.$1),
        containsAll([init, first]),
      );
    }
  });

  test(
    'streams HLS and forwards byte ranges for the authenticated original',
    () async {
      const media = '/api/v1/media/video-1';
      const playlist = '$media/hls/master.m3u8';
      const segment = '$media/hls/v0/segment-00001.m4s';
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));
      final upstreamUrl = Uri.parse('http://127.0.0.1:${upstream.port}');
      final upstreamRequests = <String>[];
      upstream.listen((request) async {
        final response = request.response;
        upstreamRequests.add(request.uri.path);
        switch (request.uri.path) {
          case playlist:
            expect(request.uri.queryParameters['token'], 'preview-token');
            expect(
              request.headers.value(HttpHeaders.authorizationHeader),
              isNull,
            );
            response.headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            );
            response.write('#EXTM3U\n$segment?token=preview-token\n');
          case segment:
            expect(request.uri.queryParameters['token'], 'preview-token');
            response.write('segment bytes');
          case media:
            expect(
              request.headers.value(HttpHeaders.authorizationHeader),
              'Bearer original-token',
            );
            if (request.method == 'HEAD') {
              response.contentLength = 3;
            } else {
              expect(
                request.headers.value(HttpHeaders.rangeHeader),
                'bytes=1-2',
              );
              response
                ..statusCode = HttpStatus.partialContent
                ..contentLength = 2
                ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 1-2/3')
                ..write('bc');
            }
        }
        await response.close();
      });

      final stream = VideoPreviewStream(upstreamUrl.resolve(media), {
        HttpHeaders.authorizationHeader: 'Bearer original-token',
      });
      addTearDown(stream.close);
      await stream.start();
      final local = stream.preview(
        upstreamUrl.resolve('$playlist?token=preview-token'),
      );
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<HttpClientResponse> get(Uri uri) async =>
          (await client.getUrl(uri)).close();

      final master = await get(local);
      expect(master.statusCode, HttpStatus.ok);
      final body = await master
          .transform(const SystemEncoding().decoder)
          .join();
      final chunk = await get(local.resolve(body.split('\n')[1]));
      expect(chunk.statusCode, HttpStatus.ok);
      expect(
        await chunk.expand((bytes) => bytes).toList(),
        'segment bytes'.codeUnits,
      );

      final header = await (await client.headUrl(stream.original)).close();
      expect(header.statusCode, HttpStatus.ok);
      expect(header.contentLength, 3);
      await header.drain<void>();

      final request = await client.getUrl(stream.original);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=1-2');
      final original = await request.close();
      expect(original.statusCode, HttpStatus.partialContent);
      expect(
        original.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 1-2/3',
      );
      expect(await original.expand((bytes) => bytes).toList(), [98, 99]);

      for (final path in [
        '$media?key=wrong',
        '$playlist?token=wrong',
        '/api/v1/admin/backup?token=preview-token',
      ]) {
        final denied = await get(local.resolve(path));
        expect(denied.statusCode, HttpStatus.notFound);
        await denied.drain<void>();
      }
      expect(upstreamRequests, [playlist, segment, media, media]);
    },
  );
}
