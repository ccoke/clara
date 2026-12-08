import 'dart:io';
import 'dart:typed_data';

import 'package:clara_app/video_segment_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'evicts older startup data and clear invalidates pending downloads',
    () async {
      final root = await Directory.systemTemp.createTemp('clara-segment-cache');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final cache = VideoSegmentCache(directory: () async => root, maxBytes: 4);
      const first = '/v1/segment-00000.m4s';
      const second = '/v1/segment-00001.m4s';
      final data = Uint8List.fromList([1, 2, 3, 4]);
      final generation = cache.generation;
      await cache.write('version', first, data, generation);
      final old = await root
          .list(recursive: true)
          .where((entry) => entry is File)
          .cast<File>()
          .single;
      await old.setLastModified(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      // Reopen the private cache index as if the process had restarted.
      final reopened = VideoSegmentCache(
        directory: () async => root,
        maxBytes: 4,
      );
      expect(await reopened.read('version', first, reopened.generation), data);
      await old.setLastModified(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      await reopened.write('version', second, data, reopened.generation);
      expect(
        await reopened.read('version', first, reopened.generation),
        isNull,
      );
      expect(await reopened.read('version', second, reopened.generation), data);
      expect(await reopened.sizeBytes(), 4);

      await cache.clear();
      await cache.write('version', first, data, generation);
      expect(await cache.sizeBytes(), 0);
    },
  );
}
