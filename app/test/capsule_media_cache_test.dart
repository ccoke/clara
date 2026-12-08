import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:clara_app/api.dart';
import 'package:clara_app/capsule_media_cache.dart';
import 'package:flutter_test/flutter_test.dart';

// A one-pixel JPEG served by the poster fixture.
final _jpeg = base64Decode(
  '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRof'
  'Hh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwh'
  'MjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAAR'
  'CAABAAEDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAb/xAAUEAEAAAAAAAAAAAAA'
  'AAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAABQb/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oA'
  'DAMBAAIRAxEAPwCaAEql/9k=',
);

void main() {
  late Directory sandbox;
  late Directory cacheDirectory;
  late HttpServer server;
  late ClaraApi api;
  late Uint8List photo;
  late List<String> requests;
  late Completer<void> requestStarted;
  late Completer<void> releaseRequest;

  setUpAll(() async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xff9b432f), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final image = await picture.toImage(600, 300);
    photo = Uint8List.sublistView(
      (await image.toByteData(format: ui.ImageByteFormat.png))!,
    );
    image.dispose();
    picture.dispose();
  });

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('clara-media-cache-test');
    cacheDirectory = Directory('${sandbox.path}/previews');
    requests = [];
    requestStarted = Completer();
    releaseRequest = Completer();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.pathSegments;
      final suffix = path.last == 'poster' || path.last == 'thumbnail'
          ? '/${path.last}'
          : '';
      final previewRequest = suffix.isNotEmpty;
      final media = previewRequest ? path[path.length - 2] : path.last;
      requests.add('${request.method} $media$suffix');
      expect(request.headers.value('authorization'), 'Bearer test-token');
      if (media == 'blocked' && !previewRequest) {
        requestStarted.complete();
        await releaseRequest.future;
      }
      final response = request.response;
      if (suffix == '/poster') {
        if (media == 'ready') {
          response.headers.contentType = ContentType('image', 'jpeg');
          response.add(_jpeg);
        } else {
          response.statusCode = HttpStatus.notFound;
        }
      } else if (suffix == '/thumbnail') {
        response.headers.contentType = ContentType('image', 'jpeg');
        response.headers.set('x-clara-thumbnail', '1');
        response.contentLength = _jpeg.length;
        if (request.method == 'GET') response.add(_jpeg);
      } else if (media == 'photo') {
        response.headers.contentType = ContentType('image', 'png');
        response.contentLength = photo.length;
        if (request.method == 'GET') response.add(photo);
      } else {
        response.headers.contentType = ContentType('video', 'mp4');
      }
      await response.close();
    });
    api = ClaraApi(
      baseUrl: 'http://127.0.0.1:${server.port}/api/v1',
      token: 'test-token',
    );
  });

  tearDown(() async {
    if (!releaseRequest.isCompleted) releaseRequest.complete();
    await server.close(force: true);
    await sandbox.delete(recursive: true);
  });

  CapsuleMediaCache newCache({int maxBytes = 64 * 1024 * 1024}) =>
      CapsuleMediaCache(
        directory: () async => cacheDirectory,
        maxBytes: maxBytes,
      );

  Future<CapsuleMediaPreview> read(
    CapsuleMediaCache cache,
    String mediaId, {
    String scope = 'test-account',
  }) => cache.load(scope: scope, api: api, mediaId: mediaId);

  test(
    'disk hits persist across cache instances and stay account-scoped',
    () async {
      final cache = newCache();
      final parallel = await Future.wait([
        read(cache, 'photo'),
        read(cache, 'photo'),
      ]);
      expect(requests, ['HEAD photo', 'GET photo/thumbnail']);
      expect(parallel.first.thumbnail, isNotNull);
      expect(parallel.first.thumbnail, parallel.last.thumbnail);
      final codec = await ui.instantiateImageCodec(parallel.first.thumbnail!);
      final image = (await codec.getNextFrame()).image;
      expect((image.width, image.height), (1, 1));
      image.dispose();
      codec.dispose();

      final reopened = newCache();
      expect(
        (await read(reopened, 'photo')).thumbnail,
        parallel.first.thumbnail,
      );
      expect(requests, ['HEAD photo', 'GET photo/thumbnail']);

      await read(reopened, 'photo', scope: 'another-account');
      expect(requests, [
        'HEAD photo',
        'GET photo/thumbnail',
        'HEAD photo',
        'GET photo/thumbnail',
      ]);
    },
  );

  test(
    'unavailable posters never download the original and respect the LRU',
    () async {
      final cache = newCache(maxBytes: 2);
      for (final media in ['one', 'two', 'one', 'three']) {
        expect((await read(cache, media)).isVideo, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(await cache.sizeBytes(), 2);
      await read(cache, 'one');
      await read(cache, 'two');
      expect(requests, [
        'HEAD one',
        'GET one/poster',
        'HEAD two',
        'GET two/poster',
        'HEAD three',
        'GET three/poster',
        'HEAD one',
        'GET one/poster',
        'HEAD two',
        'GET two/poster',
      ]);
    },
  );

  test(
    'a cached first frame keeps the video type and replaces legacy markers',
    () async {
      final key = base64Url.encode(
        utf8.encode(jsonEncode(['test-account', 'ready'])),
      );
      await cacheDirectory.create();
      await File('${cacheDirectory.path}/$key.preview').writeAsBytes([1]);

      final preview = await read(newCache(), 'ready');
      expect(preview.isVideo, isTrue);
      expect(preview.thumbnail, _jpeg);
      final cached = await read(newCache(), 'ready');
      expect(cached.isVideo, isTrue);
      expect(cached.thumbnail, _jpeg);
      expect(requests, ['HEAD ready', 'GET ready/poster']);
    },
  );

  test(
    'clearing invalidates an in-flight cache write and preserves other files',
    () async {
      final cache = newCache();
      final offlineDraft = File('${sandbox.path}/offline-draft');
      await offlineDraft.writeAsString('草稿');
      await read(cache, 'ready');

      final loading = read(cache, 'blocked');
      await requestStarted.future;
      await cache.clear();
      releaseRequest.complete();
      expect((await loading).isVideo, isTrue);

      expect(await cache.sizeBytes(), 0);
      expect(await offlineDraft.readAsString(), '草稿');
    },
  );
}
