import 'dart:async';

import 'package:clara_app/api.dart';
import 'package:clara_app/webdav_gallery.dart';
import 'package:clara_app/webdav_hls_status.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';
// The player plugin's platform interface lets this test play without Android.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

typedef _SearchPage = ({
  List<Map<String, dynamic>> items,
  int? nextOffset,
  bool indexing,
  bool indexError,
});

const _videoPath = '2025/旅行 & 海边.mp4';
const _thumbnailPath =
    '/api/v1/media-sources/webdav-preview/dav?path=2025%2F旅行%20%26%20海边.mp4';
const _video = {
  'path': _videoPath,
  'name': '旅行 & 海边.mp4',
  'contentType': 'video/mp4',
  'previewUrl': _thumbnailPath,
};
const _photo = {
  'path': '2024/旅行.jpg',
  'name': '旅行.jpg',
  'contentType': 'image/jpeg',
};
const _folder = {'path': '2025', 'name': '2025', 'directory': true};

class _GalleryApi extends ClaraApi {
  _GalleryApi({this.paginateDate = false})
    : super(
        baseUrl: 'https://clara.test/family/api/v1',
        token: 'clara-session',
      );

  final bool paginateDate;
  final browsedPaths = <String>[];
  final compatibilityRequests = <Uri>[];

  @override
  Uri webDAVVideoPreviewUri(String sourceId, String path) {
    final uri = super.webDAVVideoPreviewUri(sourceId, path);
    compatibilityRequests.add(uri);
    return uri;
  }

  WebDavHlsStatus rendition = const WebDavHlsStatus(
    path: _videoPath,
    status: 'original',
  );
  int conversionStarts = 0;
  Future<WebDavHlsStatus>? statusResponse;

  @override
  Future<WebDavHlsStatus> webDAVHlsStatus(
    String sourceId,
    String path, {
    bool start = false,
  }) async {
    if (start) {
      conversionStarts++;
      rendition = WebDavHlsStatus(path: path, status: 'queued');
    }
    if (statusResponse case final response?) return response;
    return rendition;
  }

  @override
  Future<List<WebDavHlsStatus>> webDAVHlsStatuses(
    String sourceId,
    List<String> paths,
  ) async => paths.contains(rendition.path) ? [rendition] : [];

  final generatedThumbnails = <(String, String)>[];

  @override
  Future<Uint8List?> loadWebDAVThumbnail(String sourceId, String path) async {
    generatedThumbnails.add((sourceId, path));
    return null;
  }

  final browseRequests = <(String, String)>[];
  final searchRequests = <(String, int)>[];
  final searchFilters = <(String, String, DateTime?)>[];
  final pendingSearch = Completer<_SearchPage>();
  Future<_SearchPage>? datedNextPage;

  @override
  Future<List<Map<String, dynamic>>> browseWebDAV(
    String sourceId,
    String path,
  ) async {
    browsedPaths.add(path);
    browseRequests.add((sourceId, path));
    return path.isEmpty ? [_folder, _photo] : [_video];
  }

  @override
  Future<_SearchPage> searchWebDAV(
    String sourceId,
    String query, {
    int offset = 0,
    DateTime? date,
  }) async {
    searchRequests.add((query, offset));
    searchFilters.add((sourceId, query, date));
    if (date != null) {
      if (paginateDate) {
        if (datedNextPage case final pending? when offset > 0) return pending;
        return (
          items: offset == 0 ? [_photo] : [_video],
          nextOffset: offset == 0 ? 60 : null,
          indexing: false,
          indexError: false,
        );
      }
      return (
        items: [_photo],
        nextOffset: null,
        indexing: false,
        indexError: false,
      );
    }
    if (query == '过期') return pendingSearch.future;
    return (
      items: offset == 0 ? [_video] : [_photo],
      nextOffset: offset == 0 ? 60 : null,
      indexing: offset == 0,
      indexError: false,
    );
  }
}

class _GalleryVideoPlatform extends VideoPlayerPlatform {
  _GalleryVideoPlatform({this.rejectOriginal = false});

  final bool rejectOriginal;
  final sources = <DataSource>[];
  final played = <int>[];

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    sources.add(options.dataSource);
    return sources.length;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    if (rejectOriginal &&
        sources[playerId - 1].sourceType == DataSourceType.network) {
      return Stream.error(
        PlatformException(
          code: 'VideoError',
          message: 'Unsupported video codec',
        ),
      );
    }
    return Stream.value(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(seconds: 20),
        size: const Size(640, 360),
      ),
    );
  }

  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> play(int playerId) async => played.add(playerId);

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Future<void> dispose(int playerId) async {}
}

Future<void> _openGallery(
  WidgetTester tester,
  _GalleryApi api, {
  required bool previewEnabled,
  bool multipleSources = false,
  DateTime? initialDate,
  List<WebDavBookmark> bookmarks = const [],
  Future<void> Function(List<WebDavBookmark>)? saveBookmarks,
  ValueChanged<List<WebDavGalleryAsset>?>? onSelected,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(360, 800);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              final assets = await showWebDavGallery(
                context,
                api: api,
                sources: [
                  WebDavGallerySource(
                    'dav',
                    '家庭 NAS',
                    previewEnabled: previewEnabled,
                  ),
                  if (multipleSources)
                    const WebDavGallerySource(
                      'backup',
                      '备用 NAS',
                      previewEnabled: false,
                    ),
                ],
                initialDate: initialDate,
                bookmarks: bookmarks,
                saveBookmarks: saveBookmarks,
              );
              onSelected?.call(assets);
            },
            child: const Text('WebDAV 选择素材'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('WebDAV 选择素材'));
  await tester.pumpAndSettle();
}

Finder _mediaTile(String name) => find.byWidgetPredicate(
  (widget) => widget is Semantics && widget.properties.label == '预览 $name',
);

Future<void> _switchSource(WidgetTester tester, String name) async {
  await tester.tap(find.byType(PopupMenuButton<WebDavGallerySource>));
  await tester.pumpAndSettle();
  await tester.tap(
    find.widgetWithText(CheckedPopupMenuItem<WebDavGallerySource>, name),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows HLS conversion progress and opens the completed HLS', (
    tester,
  ) async {
    final api = _GalleryApi();
    final originalPlatform = VideoPlayerPlatform.instance;
    final platform = _GalleryVideoPlatform();
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = originalPlatform);

    await _openGallery(tester, api, previewEnabled: false);
    await tester.tap(find.text('2025'));
    await tester.pumpAndSettle();
    expect(find.text('原片'), findsOneWidget);

    await tester.tap(_mediaTile('旅行 & 海边.mp4'));
    await tester.pumpAndSettle();
    expect(find.text('转 HLS'), findsOneWidget);
    await tester.tap(find.text('转 HLS'));
    await tester.pump();
    expect(api.conversionStarts, 1);
    expect(find.text('等待转码'), findsOneWidget);

    api.rendition = const WebDavHlsStatus(
      path: _videoPath,
      status: 'processing',
      phase: 'transcoding',
      progress: 0.45,
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('正在生成 HLS 分片 45%'), findsOneWidget);

    api.rendition = const WebDavHlsStatus(
      path: _videoPath,
      status: 'ready',
      version: 'version123',
      playlistUrl:
          '/api/v1/media-sources/webdav-hls/dav/assets/version123/master.m3u8',
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(find.text('HLS'), findsOneWidget);
    final lastSource = platform.sources.last;
    expect(lastSource.formatHint, VideoFormat.hls);
    expect(
      lastSource.uri,
      'https://clara.test/family/api/v1/media-sources/webdav-hls/dav/assets/version123/master.m3u8',
    );
    expect(lastSource.httpHeaders, {'authorization': 'Bearer clara-session'});
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(find.text('HLS'), findsOneWidget);
  });

  testWidgets('validates a ready badge before starting cached HLS playback', (
    tester,
  ) async {
    final current = Completer<WebDavHlsStatus>();
    final api = _GalleryApi()
      ..rendition = const WebDavHlsStatus(
        path: _videoPath,
        status: 'ready',
        version: 'stale',
        playlistUrl:
            '/api/v1/media-sources/webdav-hls/dav/assets/stale/master.m3u8',
      )
      ..statusResponse = current.future;
    final originalPlatform = VideoPlayerPlatform.instance;
    final platform = _GalleryVideoPlatform();
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = originalPlatform);

    await _openGallery(tester, api, previewEnabled: false);
    await tester.tap(find.text('2025'));
    await tester.pumpAndSettle();
    expect(find.text('HLS'), findsOneWidget);
    await tester.tap(_mediaTile('旅行 & 海边.mp4'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(platform.sources, isEmpty);

    current.complete(
      const WebDavHlsStatus(path: _videoPath, status: 'original'),
    );
    await tester.pumpAndSettle();
    expect(platform.sources.single.uri, contains('webdav-original'));
    expect(find.text('转 HLS'), findsOneWidget);
  });

  testWidgets('requests a compatible preview when original playback fails', (
    tester,
  ) async {
    final api = _GalleryApi();
    final originalPlatform = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = _GalleryVideoPlatform(rejectOriginal: true);
    addTearDown(() => VideoPlayerPlatform.instance = originalPlatform);

    await _openGallery(tester, api, previewEnabled: false);
    await tester.tap(find.text('2025'));
    await tester.pumpAndSettle();
    expect(api.compatibilityRequests, isEmpty);

    await tester.tap(_mediaTile('旅行 & 海边.mp4'));
    await tester.pumpAndSettle();
    final uri = api.compatibilityRequests.single;
    expect(uri.path, '/family/api/v1/media-sources/webdav-video-preview/dav');
    expect(uri.queryParameters['path'], _videoPath);
  });

  testWidgets('uses the authorized thumbnail URL exactly once when enabled', (
    tester,
  ) async {
    final api = _GalleryApi();
    await _openGallery(tester, api, previewEnabled: true);
    expect(find.byType(Image), findsNothing);
    expect(api.generatedThumbnails, [('dav', '2024/旅行.jpg')]);
    await tester.tap(find.text('2025'));
    await tester.pumpAndSettle();

    final image = tester.widget<Image>(find.byType(Image));
    final provider = image.image as ResizeImage;
    final network = provider.imageProvider as NetworkImage;
    final url = Uri.parse(network.url);
    expect(url.origin, 'https://clara.test');
    expect(url.path, '/family/api/v1/media-sources/webdav-preview/dav');
    expect(url.queryParameters['path'], _videoPath);
    expect(network.headers, {'authorization': 'Bearer clara-session'});
    expect(api.webDAVThumbnailUri('https://other.test/preview.jpg'), isNull);
    expect(find.byType(VideoPlayer), findsNothing);
  });

  testWidgets(
    'disabled cache uses placeholders and streams video only on tap',
    (tester) async {
      final api = _GalleryApi();
      final originalPlatform = VideoPlayerPlatform.instance;
      final platform = _GalleryVideoPlatform();
      VideoPlayerPlatform.instance = platform;
      addTearDown(() => VideoPlayerPlatform.instance = originalPlatform);

      await _openGallery(tester, api, previewEnabled: false);
      await tester.tap(find.text('2025'));
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      expect(platform.sources, isEmpty);

      await tester.tap(_mediaTile('旅行 & 海边.mp4'));
      await tester.pumpAndSettle();
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(
        tester
            .widget<VideoProgressIndicator>(find.byType(VideoProgressIndicator))
            .allowScrubbing,
        isTrue,
      );
      final source = platform.sources.single;
      final url = Uri.parse(source.uri!);
      expect(source.sourceType, DataSourceType.network);
      expect(url.origin, 'https://clara.test');
      expect(url.path, '/family/api/v1/media-sources/webdav-original/dav');
      expect(url.queryParameters['path'], _videoPath);
      expect(source.httpHeaders, {'authorization': 'Bearer clara-session'});

      await tester.tap(find.widgetWithIcon(IconButton, Icons.play_arrow));
      await tester.pumpAndSettle();
      expect(platform.played, [1]);
      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();
      expect(find.byType(VideoPlayer, skipOffstage: false), findsNothing);
      expect(find.text('家庭 NAS'), findsOneWidget);

      await tester.tap(find.byTooltip('上一级目录'));
      await tester.pumpAndSettle();
      await tester.tap(_mediaTile('旅行.jpg'));
      await tester.pumpAndSettle();
      final image = tester.widget<Image>(find.byType(Image));
      final network = image.image as NetworkImage;
      final imageUrl = Uri.parse(network.url);
      expect(imageUrl.path, '/family/api/v1/media-sources/webdav-original/dav');
      expect(imageUrl.queryParameters['path'], _photo['path']);
      expect(network.headers, {'authorization': 'Bearer clara-session'});
    },
  );

  testWidgets(
    'keeps ordered paths through folder browsing and debounced search',
    (tester) async {
      final api = _GalleryApi();
      List<WebDavGalleryAsset>? selected;
      await _openGallery(
        tester,
        api,
        previewEnabled: false,
        onSelected: (assets) => selected = assets,
      );
      await tester.tap(find.byTooltip('选择 旅行.jpg'));
      await tester.tap(find.text('2025'));
      await tester.pumpAndSettle();
      expect(api.browsedPaths, ['', '2025']);
      await tester.tap(find.byTooltip('选择 旅行 & 海边.mp4'));
      await tester.pumpAndSettle();
      expect(find.text('导入（2）'), findsOneWidget);

      final field = find.byType(TextField);
      await tester.enterText(field, '过期');
      await tester.pump(const Duration(milliseconds: 350));
      expect(api.searchRequests, [('过期', 0)]);
      await tester.enterText(field, '旅');
      await tester.pump(const Duration(milliseconds: 150));
      await tester.enterText(field, '旅行');
      await tester.pumpAndSettle();
      expect(api.searchRequests, [('过期', 0), ('旅行', 0)]);
      expect(find.byTooltip('取消选择 旅行 & 海边.mp4'), findsOneWidget);

      api.pendingSearch.complete((
        items: const <Map<String, dynamic>>[],
        nextOffset: null,
        indexing: false,
        indexError: true,
      ));
      await tester.pumpAndSettle();
      expect(find.text('搜索索引暂不可用'), findsNothing);
      expect(find.textContaining('索引正在建立'), findsOneWidget);

      await tester.tap(find.text('加载更多'));
      await tester.pumpAndSettle();
      expect(api.searchRequests.last, ('旅行', 60));
      expect(find.byTooltip('取消选择 旅行.jpg'), findsOneWidget);

      await tester.tap(find.text('导入（2）'));
      await tester.pumpAndSettle();
      expect(selected?.map((asset) => asset.id), [_photo['path'], _videoPath]);
    },
  );

  testWidgets('opens with the capsule date and combines it with text search', (
    tester,
  ) async {
    final api = _GalleryApi();
    final capsuleDate = DateTime(2025, 11, 28);
    await _openGallery(
      tester,
      api,
      previewEnabled: false,
      initialDate: capsuleDate,
    );
    expect(api.searchFilters, [('dav', '', capsuleDate)]);
    expect(api.browseRequests, isEmpty);
    expect(find.byTooltip('选择 旅行.jpg'), findsOneWidget);
    expect(find.byTooltip('清除日期筛选'), findsOneWidget);

    final field = find.byType(TextField);
    await tester.enterText(field, '旅行');
    await tester.pumpAndSettle();
    expect(api.searchFilters.last, ('dav', '旅行', capsuleDate));

    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    expect(api.searchFilters.last, ('dav', '', capsuleDate));

    await tester.tap(find.byTooltip('清除日期筛选'));
    await tester.pumpAndSettle();
    expect(api.browseRequests, [('dav', '')]);
    expect(find.text('按日期搜索'), findsOneWidget);
    expect(find.text('全选'), findsNothing);
  });

  testWidgets('selects paged date and search results in the current tab', (
    tester,
  ) async {
    final api = _GalleryApi(paginateDate: true);
    final date = DateTime(2025, 11, 28);
    List<WebDavGalleryAsset>? selection;
    await _openGallery(
      tester,
      api,
      previewEnabled: false,
      initialDate: date,
      onSelected: (assets) => selection = assets,
    );

    await tester.enterText(find.byType(TextField), '旅行');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('选择 旅行.jpg'));
    await tester.tap(find.text('视频'));
    await tester.pumpAndSettle();
    expect(find.text('旅行 & 海边.mp4'), findsNothing);

    final nextPage = Completer<_SearchPage>();
    api.datedNextPage = nextPage.future;
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('正在全选…'), findsOneWidget);
    nextPage.completeError(StateError('page unavailable'));
    await tester.pumpAndSettle();
    expect(find.text('导入（1）'), findsOneWidget);
    expect(find.text('加载失败，重试'), findsOneWidget);

    api.datedNextPage = null;
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(api.searchRequests.last, ('旅行', 60));
    expect(api.searchFilters.last, ('dav', '旅行', date));
    expect(find.text('导入（2）'), findsOneWidget);
    expect(find.byTooltip('取消选择 旅行 & 海边.mp4'), findsOneWidget);

    await tester.tap(find.text('取消全选'));
    await tester.pumpAndSettle();
    expect(find.text('导入（1）'), findsOneWidget);
    await tester.tap(find.text('导入（1）'));
    await tester.pumpAndSettle();
    expect(selection?.single.id, _photo['path']);
  });

  testWidgets('keeps equal paths from different sources as distinct assets', (
    tester,
  ) async {
    final api = _GalleryApi();
    List<WebDavGalleryAsset>? selected;
    await _openGallery(
      tester,
      api,
      previewEnabled: false,
      multipleSources: true,
      onSelected: (value) => selected = value,
    );
    await tester.tap(find.byTooltip('选择 旅行.jpg'));
    await tester.pumpAndSettle();
    await _switchSource(tester, '备用 NAS');
    expect(api.browseRequests, [('dav', ''), ('backup', '')]);
    expect(find.byTooltip('选择 旅行.jpg'), findsOneWidget);
    await tester.tap(find.byTooltip('选择 旅行.jpg'));
    await tester.pumpAndSettle();
    expect(find.text('导入（2）'), findsOneWidget);

    await tester.tap(find.text('预览'));
    await tester.pumpAndSettle();
    Uri imageUrl() {
      final image = tester.widget<Image>(find.byType(Image).first);
      return Uri.parse((image.image as NetworkImage).url);
    }

    expect(imageUrl().path, endsWith('/webdav-original/dav'));
    await tester.drag(find.byType(PageView), const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    expect(imageUrl().path, endsWith('/webdav-original/backup'));
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();

    await tester.tap(find.text('导入（2）'));
    await tester.pumpAndSettle();
    expect(selected?.map((asset) => (asset.source.id, asset.id)), [
      ('dav', _photo['path']),
      ('backup', _photo['path']),
    ]);
  });

  testWidgets('saves folder bookmarks and jumps across sources', (
    tester,
  ) async {
    final api = _GalleryApi();
    final saves = <List<WebDavBookmark>>[];
    await _openGallery(
      tester,
      api,
      previewEnabled: false,
      multipleSources: true,
      saveBookmarks: (items) async => saves.add(items),
    );
    await tester.tap(find.text('2025'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('收藏当前目录'));
    await tester.pumpAndSettle();
    const favorite = (sourceId: 'dav', path: '2025');
    expect(saves, [
      [favorite],
    ]);
    expect(find.byTooltip('取消收藏当前目录'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    await _openGallery(
      tester,
      api,
      previewEnabled: false,
      multipleSources: true,
      bookmarks: saves.single,
      saveBookmarks: (items) async => saves.add(items),
    );
    await _switchSource(tester, '备用 NAS');
    await tester.tap(find.byTooltip('收藏目录'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '家庭 NAS'));
    await tester.pumpAndSettle();
    expect(api.browseRequests.last, ('dav', '2025'));
    expect(find.byTooltip('选择 旅行 & 海边.mp4'), findsOneWidget);
    await tester.tap(find.byTooltip('取消收藏当前目录'));
    await tester.pumpAndSettle();
    expect(saves, [
      [favorite],
      <WebDavBookmark>[],
    ]);
  });
}
