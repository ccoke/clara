import 'dart:async';
import 'dart:io';

import 'package:clara_app/api.dart';
import 'package:clara_app/capsule_draft_media.dart';
import 'package:clara_app/offline_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _LocalHttpOverrides extends HttpOverrides {}

class _PendingUpload {
  _PendingUpload(this.id, this.progress, this.cancelled);

  final String id;
  final void Function(int, int) progress;
  final Future<void> cancelled;
  final result = Completer<String>();
}

class _UploadApi extends ClaraApi {
  _UploadApi() : super(baseUrl: 'http://localhost', token: 'test');

  final calls = StreamController<_PendingUpload>();

  @override
  Future<String> uploadFile(
    String path, {
    String? uploadId,
    void Function(int, int)? onProgress,
    Future<void>? cancelled,
  }) {
    final upload = _PendingUpload(uploadId!, onProgress!, cancelled!);
    calls.add(upload);
    return upload.result.future;
  }
}

Future<void> _when(CapsuleDraftMedia draft, bool Function() condition) {
  if (condition()) return Future.value();
  final completer = Completer<void>();
  void listener() {
    if (!condition()) return;
    draft.removeListener(listener);
    completer.complete();
  }

  draft.addListener(listener);
  return completer.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('draft occupies slots immediately, reports real progress and maintains order', () async {
    final temp = await Directory.systemTemp.createTemp('clara-draft-test');
    const storage = MethodChannel('clara/storage');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(storage, (_) async => temp.path);
    final store = await OfflineStore.open(
      server: 'http://localhost',
      instanceId: 'test',
      userId: 'user',
      historyGeneration: 1,
      permissionRevision: 1,
    );
    final api = _UploadApi();
    final draft = CapsuleDraftMedia(api, store);
    final calls = StreamIterator(api.calls.stream);
    addTearDown(() async {
      draft.dispose();
      await calls.cancel();
      await api.calls.close();
      messenger.setMockMethodCallHandler(storage, null);
      await temp.delete(recursive: true);
    });
    final source = await File('${temp.path}/clip.mp4').writeAsString('video');
    final exporting = Completer<String>();
    draft.addLocal(name: '慢视频', isVideo: true, open: () => exporting.future);
    draft.addLocal(name: '照片', isVideo: false, open: () async => source.path);
    final remoteTransfer = Completer<void Function(DAVImportProgress)>();
    final remoteImport = Completer<String>();
    draft.addImport(
      name: '导入素材',
      import: (report, _) {
        remoteTransfer.complete(report);
        return remoteImport.future;
      },
    );

    expect(draft.items.map((item) => item.name), ['慢视频', '照片', '导入素材']);
    expect(draft.items.last.status, DraftMediaStatus.queued);
    expect(draft.canSave, isFalse);

    expect(await calls.moveNext(), isTrue);
    final firstCall = calls.current;
    firstCall.progress(2, 5);
    expect(draft.items[1].statusLabel, '上传中 40%');
    draft.reorder(1, 0);
    firstCall.result.completeError(ClaraApiException('请重新登录', 401, null));
    await _when(
      draft,
      () => draft.items.first.status == DraftMediaStatus.failed,
    );
    expect(draft.items.first.error, '请重新登录');
    expect(draft.canSave, isFalse);

    final report = await remoteTransfer.future;
    expect(draft.items.last.statusLabel, '等待来源响应');
    report(
      const DAVImportProgress(
        'transferring',
        receivedBytes: 64 * 1024 * 1024,
        totalBytes: 128 * 1024 * 1024,
        bytesPerSecond: 8 * 1024 * 1024,
      ),
    );
    expect(draft.items.last.progress, 0.5);
    expect(draft.items.last.statusLabel, '64 MiB / 128 MiB\n8 MiB/s');
    report(const DAVImportProgress('saving'));
    expect(draft.items.last.statusLabel, '正在保存');
    remoteImport.complete('imported');
    await _when(draft, () => draft.items.last.mediaId == 'imported');
    draft.retry(draft.items.first);
    expect(await calls.moveNext(), isTrue);
    final retry = calls.current;
    expect(retry.id, firstCall.id);
    retry.result.complete('uploaded-photo');
    await _when(draft, () => draft.items.first.mediaId == 'uploaded-photo');
    expect(draft.mediaIds, ['uploaded-photo', 'imported']);

    exporting.complete(source.path);
    expect(await calls.moveNext(), isTrue);
    final removed = calls.current;
    draft.remove(removed.id);
    await removed.cancelled;
    removed.result.complete('late-removed-video');
    await Future<void>.delayed(Duration.zero);
    await store.flushWrites();
    expect(draft.canSave, isTrue);
    expect(draft.mediaIds, ['uploaded-photo', 'imported']);
    expect(draft.localMediaIds, isEmpty);
  });
  test(
    'upload reports server-confirmed offsets when the same session resumes',
    () async {
      final temp = await Directory.systemTemp.createTemp('clara-upload-test');
      final file = await File('${temp.path}/test.mp4')
          .writeAsBytes(List.filled(4 * 1024 * 1024 + 2, 1));
      final size = await file.length();
      final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await listener.close(force: true);
        await temp.delete(recursive: true);
      });
      var bytesReceived = 0;
      var offset = 0;
      var rejectLastChunk = true;
      final ranges = <String>[];
      listener.listen((request) async {
        final response = request.response;
        response.headers.contentType = ContentType.json;
        switch (request.method) {
          case 'POST':
            await request.drain<void>();
          case 'PUT':
            final range = request.headers.value('content-range')!;
            ranges.add(range);
            final length = await request.fold(
              0,
              (int sum, data) => sum + data.length,
            );
            if (offset > 0 && rejectLastChunk) {
              rejectLastChunk = false;
              response.statusCode = 503;
              response.write('{"error":"请重试"}');
              await response.close();
              return;
            }
            bytesReceived += length;
            offset += length;
        }
        response.write(
          '{"offset":$offset,"size":$size,'
          '"status":"${offset == size ? 'stored' : 'uploading'}",'
          '"id":${offset == size ? '"remote"' : 'null'}}',
        );
        await response.close();
      });
      final api = ClaraApi(
        baseUrl: 'http://127.0.0.1:${listener.port}',
        token: 'test',
      );
      final progress = <int>[];
      Future<String> upload() => HttpOverrides.runWithHttpOverrides(
        () => api.uploadFile(
          file.path,
          uploadId: 'stable',
          onProgress: (confirmed, total) {
            expect(total, size);
            progress.add(confirmed);
          },
        ),
        _LocalHttpOverrides(),
      );
      await expectLater(upload(), throwsA(isA<ClaraApiException>()));
      const chunk = 4 * 1024 * 1024;
      expect(progress, [0, chunk]);
      expect(await upload(), 'remote');
      expect(progress, [0, chunk, chunk, size]);
      expect(ranges, [
        'bytes 0-${chunk - 1}/$size',
        'bytes $chunk-${size - 1}/$size',
        'bytes $chunk-${size - 1}/$size',
      ]);
      expect(bytesReceived, size);
    },
  );
  test('remote import consumes progress before the final response', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final observed = Completer<void>();
    server.listen((request) async {
      await request.drain<void>();
      expect(request.headers.value('authorization'), 'Bearer session');
      expect(request.headers.value('accept'), contains('application/x-ndjson'));
      final response = request.response;
      response.bufferOutput = false;
      response.headers.contentType = ContentType('application', 'x-ndjson');
      response.writeln('{"phase":"waiting"}');
      response.writeln(
        '{"phase":"transferring","receivedBytes":25,"totalBytes":-1,"bytesPerSecond":5}',
      );
      await response.flush();
      await observed.future.timeout(const Duration(seconds: 3));
      response.writeln('{"phase":"saving"}');
      response.writeln(
        '{"phase":"finished","status":201,"items":[{"id":"remote"}]}',
      );
      await response.close();
    });

    final api = ClaraApi(
      baseUrl: 'http://127.0.0.1:${server.port}/api/v1',
      token: 'session',
    );
    final reports = <DAVImportProgress>[];
    final result = await HttpOverrides.runWithHttpOverrides(
      () => api.importAIAlbum(
        timelineId: 'timeline',
        personId: 1,
        mediaIds: ['video'],
        onProgress: (event) {
          reports.add(event);
          if (event.phase == 'transferring') observed.complete();
        },
      ),
      _LocalHttpOverrides(),
    ).timeout(const Duration(seconds: 5));
    expect(result.single['id'], 'remote');
    expect(reports.map((event) => event.phase), [
      'waiting',
      'transferring',
      'saving',
    ]);
    expect(reports[1].receivedBytes, 25);
    expect(reports[1].totalBytes, isNull);
    expect(reports[1].bytesPerSecond, 5);
  });
}
