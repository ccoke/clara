import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'ai_album_gallery.dart';
import 'api.dart';
import 'local_gallery.dart';
import 'webdav_gallery.dart';

typedef StickerPhoto = ({String name, Future<Uint8List> Function() read});
typedef PreparedSticker = ({String name, String altText, Uint8List png});

enum StickerPhotoSource {
  device('本机相册', Icons.photo_library_outlined),
  nas('NAS 目录', Icons.cloud_outlined),
  album('AI 相册', Icons.auto_awesome_mosaic_outlined);

  const StickerPhotoSource(this.label, this.icon);
  final String label;
  final IconData icon;
}

const _maxOriginalBytes = 64 * 1024 * 1024;

Future<List<StickerPhoto>> pickStickerPhotos(
  BuildContext context,
  ClaraApi api,
  StickerPhotoSource source,
) async {
  switch (source) {
    case StickerPhotoSource.device:
      if (Platform.isAndroid) {
        try {
          final selection = await showLocalGallery(context, imagesOnly: true);
          if (selection == null || !context.mounted) return [];
          final assets = selection.useSystemPicker
              ? await pickSystemGallery(imagesOnly: true)
              : selection.assets;
          return [
            for (final asset in assets ?? const <LocalGalleryAsset>[])
              if (!asset.isVideo)
                (
                  name: asset.name,
                  read: () async {
                    final file = File(
                      (await exportLocalGalleryAsset(asset)).path,
                    );
                    try {
                      return await _readPhotoFile(file);
                    } finally {
                      try {
                        await file.delete();
                      } on FileSystemException {
                        // Android can reclaim remaining gallery export cache files.
                      }
                    }
                  },
                ),
          ];
        } on MissingPluginException {
          // Use the generic file selector without the Android gallery bridge.
        }
      }
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: true,
      );
      return [
        for (final file in result?.files ?? const <PlatformFile>[])
          if (file.path case final path?)
            (name: file.name, read: () => _readPhotoFile(File(path))),
      ];
    case StickerPhotoSource.nas:
      final sources = await api.webDAVSources();
      if (!context.mounted) return [];
      if (sources.isEmpty) {
        throw const FormatException('请先在实例设置中启用 WebDAV 来源。');
      }
      final assets = await showWebDavGallery(
        context,
        api: api,
        sources: sources.map(WebDavGallerySource.fromMap).toList(),
        imagesOnly: true,
      );
      return _remotePhotos(api, assets);
    case StickerPhotoSource.album:
      final timelines = (await api.timelines()).where((item) => !item.archived);
      if (!context.mounted) return [];
      if (timelines.isEmpty) {
        throw const FormatException('请先在时间线中关联 AI 相册人物。');
      }
      final timeline = timelines.length == 1
          ? timelines.single
          : await _choose(context, '选择时间线', timelines, (item) => item.name);
      if (timeline == null || !context.mounted) return [];
      final people = await api.aiAlbumPeople(timeline.id);
      if (!context.mounted) return [];
      if (people.isEmpty) {
        throw const FormatException('该时间线尚未关联 AI 相册人物。');
      }
      final person = await _choose(
        context,
        '选择相册人物',
        people,
        (item) => '${item['name']}',
      );
      if (person == null || !context.mounted) return [];
      final assets = await showAIAlbumGallery(
        context,
        api: api,
        timelineId: timeline.id,
        personId: (person['id'] as num).toInt(),
        personName: '${person['name']}',
        imagesOnly: true,
      );
      return _remotePhotos(api, assets);
  }
}

Future<T?> _choose<T>(
  BuildContext context,
  String title,
  Iterable<T> items,
  String Function(T) label,
) => showModalBottomSheet<T>(
  context: context,
  showDragHandle: true,
  builder: (context) => SafeArea(
    child: ListView(
      shrinkWrap: true,
      children: [
        ListTile(title: Text(title)),
        for (final item in items)
          ListTile(
            title: Text(label(item)),
            onTap: () => Navigator.pop(context, item),
          ),
      ],
    ),
  ),
);

List<StickerPhoto> _remotePhotos(
  ClaraApi api,
  List<WebDavGalleryAsset>? assets,
) => [
  for (final asset in assets ?? const <WebDavGalleryAsset>[])
    if (!asset.isVideo)
      (name: asset.name, read: () => _readRemotePhoto(api, asset)),
];

Future<Uint8List> _readPhotoFile(File file) async {
  if (await file.length() > _maxOriginalBytes) {
    throw const FormatException('原图超过 64 MiB。');
  }
  return file.readAsBytes();
}

Future<Uint8List> _readRemotePhoto(
  ClaraApi api,
  WebDavGalleryAsset asset,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final uri = api.webDAVOriginalUri(asset.source.id, asset.id);
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    api.mediaHeaders.forEach(request.headers.set);
    final response = await request.close().timeout(const Duration(seconds: 30));
    if (response.statusCode != HttpStatus.ok) {
      throw FormatException('无法读取原图（HTTP ${response.statusCode}）。');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 30))) {
      if (bytes.length + chunk.length > _maxOriginalBytes) {
        throw const FormatException('原图超过 64 MiB。');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  } finally {
    client.close(force: true);
  }
}

Future<Uint8List> compressStickerPhoto(Uint8List bytes) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      final longest = math.max(descriptor.width, descriptor.height);
      // Retain transparency and use the first frame for animated source images.
      for (final limit in [512, 384, 256]) {
        final scale = math.min(1.0, limit / longest);
        final codec = await descriptor.instantiateCodec(
          targetWidth: math.max(1, (descriptor.width * scale).round()),
          targetHeight: math.max(1, (descriptor.height * scale).round()),
        );
        try {
          final frame = await codec.getNextFrame();
          try {
            final png = await frame.image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            if (png != null && png.lengthInBytes <= 1024 * 1024) {
              return png.buffer.asUint8List(
                png.offsetInBytes,
                png.lengthInBytes,
              );
            }
          } finally {
            frame.image.dispose();
          }
        } finally {
          codec.dispose();
        }
      }
      throw const FormatException('图片无法压缩到 1 MiB。');
    } finally {
      descriptor.dispose();
    }
  } finally {
    buffer.dispose();
  }
}
