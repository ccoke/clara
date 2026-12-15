import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'offline_store.dart';
import 'webdav_gallery.dart';

enum DraftMediaStatus {
  queued,
  preparing,
  uploading,
  importing,
  ready,
  offline,
  failed,
}

class DraftMediaItem {
  DraftMediaItem._(this.key, this.name, {this.isVideo = false, this.thumbnail});

  final String key;
  final String name;
  final bool isVideo;
  final Future<Uint8List?>? thumbnail;
  String? mediaId;
  String? localPath;
  String? previewPath;
  WebDavGalleryAsset? previewAsset;
  DraftMediaStatus status = DraftMediaStatus.queued;
  double? progress;
  DAVImportProgress? importProgress;
  String? error;
  Future<void> Function(DraftMediaItem)? _task;
  final _cancel = Completer<void>();
  bool _removed = false;
  bool _running = false;
  bool _local = false;

  String get statusLabel => switch (status) {
    DraftMediaStatus.queued => '等待处理',
    DraftMediaStatus.preparing => '准备中',
    DraftMediaStatus.uploading => '上传中 ${((progress ?? 0) * 100).floor()}%',
    DraftMediaStatus.importing => _importLabel,
    DraftMediaStatus.ready => '',
    DraftMediaStatus.offline => '待联网同步',
    DraftMediaStatus.failed => '添加失败',
  };

  String get _importLabel {
    final transfer = importProgress;
    if (transfer == null || transfer.phase == 'waiting') return '等待来源响应';
    if (transfer.phase == 'saving') return '正在保存';
    if (transfer.receivedBytes == 0) return '等待素材数据';
    final received = _transferBytes(transfer.receivedBytes);
    final total = transfer.totalBytes;
    final amount = total == null
        ? received
        : '$received / ${_transferBytes(total)}';
    final speed = transfer.bytesPerSecond;
    return speed > 0 ? '$amount\n${_transferBytes(speed)}/s' : amount;
  }

  static String _transferBytes(num bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GiB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(0)} MiB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)} KiB';
    return '${bytes.toStringAsFixed(0)} B';
  }
}

class CapsuleDraftMedia extends ChangeNotifier {
  CapsuleDraftMedia(
    this._api,
    this._store, {
    Iterable<String> existing = const [],
  }) {
    _items.addAll(
      existing.map(
        (id) => DraftMediaItem._(id, id)
          ..mediaId = id
          ..status = DraftMediaStatus.ready,
      ),
    );
  }

  final ClaraApi _api;
  final OfflineStore _store;
  final _items = <DraftMediaItem>[];
  static const _limit = 2;
  int _running = 0;
  bool _disposed = false;
  bool _picking = false;

  List<DraftMediaItem> get items => List.unmodifiable(_items);
  List<String> get mediaIds =>
      _items.map((item) => item.mediaId).nonNulls.toList();
  List<String> get localMediaIds => _items
      .where((item) => item.status == DraftMediaStatus.offline)
      .map((item) => item.key)
      .toList();
  bool get picking => _picking;
  bool get canSave => !_picking && _items.every((item) => item.mediaId != null);

  void setPicking(bool value) {
    if (_disposed) return;
    _picking = value;
    notifyListeners();
  }

  void addLocal({
    required String name,
    required bool isVideo,
    required Future<String?> Function() open,
    Future<Uint8List?>? thumbnail,
    String? previewPath,
    bool temporary = false,
  }) {
    final item =
        DraftMediaItem._(
            _api.newUploadId(),
            name,
            isVideo: isVideo,
            thumbnail: thumbnail,
          )
          .._local = true
          ..previewPath = previewPath;
    item._task = (item) async {
      var path = await _store.localMediaPath(item.key);
      if (path == null) {
        _status(item, DraftMediaStatus.preparing);
        final source = await open();
        if (source == null || source.isEmpty) {
          throw const FileSystemException('系统没有提供可读取的文件');
        }
        try {
          if (item._removed) return;
          path = await _store.cacheLocalMedia(
            mediaId: item.key,
            sourcePath: source,
            sourceName: name,
          );
        } finally {
          if (temporary) {
            try {
              await File(source).delete();
            } on FileSystemException {
              // Android can reclaim the temporary export.
            }
          }
        }
      }
      if (item._removed) return;
      item.localPath = path;
      _status(item, DraftMediaStatus.uploading);
      String remoteId;
      try {
        remoteId = await _api.uploadFile(
          path,
          uploadId: item.key,
          cancelled: item._cancel.future,
          onProgress: (confirmed, total) {
            if (item._removed || total <= 0) return;
            item.progress = confirmed / total;
            notifyListeners();
          },
        );
      } on ClaraApiException {
        rethrow;
      } on IOException catch (error) {
        if (error is! SocketException &&
            error is! HttpException &&
            error is! HandshakeException) {
          rethrow;
        }
        _offline(item);
        return;
      } on TimeoutException {
        _offline(item);
        return;
      }
      if (item._removed) return;
      await _store.aliasLocalMedia(item.key, remoteId);
      if (item._removed) return;
      item.mediaId = remoteId;
      _status(item, DraftMediaStatus.ready);
    };
    _add(item);
  }

  void addImport({
    required String name,
    required Future<String> Function(
      void Function(DAVImportProgress) onProgress,
      Future<void> cancelled,
    )
    import,
    bool isVideo = false,
    WebDavGalleryAsset? previewAsset,
  }) {
    final item = DraftMediaItem._(_api.newUploadId(), name, isVideo: isVideo)
      ..previewAsset = previewAsset;
    item._task = (item) async {
      _status(item, DraftMediaStatus.importing);
      Timer? idle;
      try {
        final id = await import((transfer) {
          if (_disposed || item._removed) return;
          idle?.cancel();
          item.importProgress = transfer;
          final total = transfer.totalBytes;
          item.progress = total == null
              ? null
              : (transfer.receivedBytes / total).clamp(0.0, 1.0);
          notifyListeners();
          if (transfer.bytesPerSecond > 0) {
            idle = Timer(const Duration(seconds: 3), () {
              if (_disposed || item._removed) return;
              item.importProgress = DAVImportProgress(
                transfer.phase,
                receivedBytes: transfer.receivedBytes,
                totalBytes: transfer.totalBytes,
              );
              notifyListeners();
            });
          }
        }, item._cancel.future);
        if (item._removed) return;
        item.mediaId = id;
        _status(item, DraftMediaStatus.ready);
      } finally {
        idle?.cancel();
      }
    };
    _add(item);
  }

  void _add(DraftMediaItem item) {
    if (_disposed) return;
    _items.add(item);
    notifyListeners();
    _pump();
  }

  void _offline(DraftMediaItem item) {
    if (item._removed) return;
    item.mediaId = item.key;
    _status(item, DraftMediaStatus.offline);
  }

  void _status(DraftMediaItem item, DraftMediaStatus status) {
    if (item._removed) return;
    item.status = status;
    notifyListeners();
  }

  void reorder(int from, int to) {
    final item = _items.removeAt(from);
    _items.insert(to, item);
    notifyListeners();
  }

  void remove(String key) {
    final item = _items.firstWhere((item) => item.key == key);
    _items.remove(item);
    _cancelItem(item);
    notifyListeners();
  }

  void retry(DraftMediaItem item) {
    if (item._removed ||
        item._running ||
        item.status != DraftMediaStatus.failed) {
      return;
    }
    item.error = null;
    item.progress = null;
    item.importProgress = null;
    _status(item, DraftMediaStatus.queued);
    _pump();
  }

  void _pump() {
    if (_disposed || _running >= _limit) return;
    for (final item in _items) {
      if (item.status != DraftMediaStatus.queued || item._running) continue;
      _running++;
      item._running = true;
      unawaited(_run(item));
      if (_running >= _limit) return;
    }
  }

  Future<void> _run(DraftMediaItem item) async {
    try {
      await item._task!(item);
    } catch (error) {
      item.error = error is ClaraApiException ? error.message : '无法读取或上传此素材';
      item.status = DraftMediaStatus.failed;
    } finally {
      item._running = false;
      _running--;
      if (item._removed) await _discard(item);
      if (!_disposed && !item._removed) notifyListeners();
      _pump();
    }
  }

  void _cancelItem(DraftMediaItem item) {
    item._removed = true;
    item._cancel.complete();
    if (!item._running) unawaited(_discard(item));
  }

  Future<void> _discard(DraftMediaItem item) async {
    if (!item._local) return;
    try {
      await _store.discardUnlinkedMedia(item.key);
    } on IOException {
      // App-private storage may already have been reclaimed.
    }
  }

  void clearAfterSave() {
    _items.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final item in _items) {
      if (item.mediaId == null) _cancelItem(item);
    }
    super.dispose();
  }
}
