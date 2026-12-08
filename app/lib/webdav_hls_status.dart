class WebDavHlsStatus {
  const WebDavHlsStatus({
    required this.path,
    required this.status,
    this.phase,
    this.progress,
    this.segmentCount = 0,
    this.error,
    this.playlistUrl,
    this.version,
  });

  factory WebDavHlsStatus.fromJson(Map<String, dynamic> json) =>
      WebDavHlsStatus(
        path: json['path'] as String? ?? '',
        status: json['status'] as String? ?? 'original',
        phase: json['phase'] as String?,
        progress: (json['progress'] as num?)?.toDouble().clamp(0.0, 1.0),
        segmentCount: (json['segmentCount'] as num?)?.toInt() ?? 0,
        error: json['error'] as String?,
        playlistUrl: json['playlistUrl'] as String?,
        version: json['version'] as String?,
      );

  final String path;
  final String status;
  final String? phase;
  final double? progress;
  final int segmentCount;
  final String? error;
  final String? playlistUrl;
  final String? version;

  bool get ready => status == 'ready';
  bool get pending => status == 'queued' || status == 'processing';
  bool get failed => status == 'failed';

  String get badge => switch (status) {
    'ready' => 'HLS',
    'queued' => '等待转码',
    'processing' => '转码中',
    'failed' => '转码失败',
    _ => '原片',
  };

  String get detail {
    final stage = switch (phase) {
      'checking' => '正在检查原始视频',
      'downloading' => '正在读取原文件',
      'transcoding' => '正在生成 HLS 分片',
      _ => badge,
    };
    final value = progress;
    return value == null || !pending
        ? stage
        : '$stage ${(value * 100).floor()}%';
  }
}

class WebDavHlsBatch {
  WebDavHlsBatch(Map<String, dynamic> json)
    : id = json['id'] as String,
      status = json['status'] as String,
      directories = (json['directories'] as num?)?.toInt() ?? 0,
      videos = (json['videos'] as num?)?.toInt() ?? 0,
      reused = (json['reused'] as num?)?.toInt() ?? 0,
      total = (json['total'] as num?)?.toInt() ?? 0,
      succeeded = (json['succeeded'] as num?)?.toInt() ?? 0,
      failed = (json['failed'] as num?)?.toInt() ?? 0,
      skipped = (json['skipped'] as num?)?.toInt() ?? 0,
      cancelled = (json['cancelled'] as num?)?.toInt() ?? 0,
      error = json['error'] as String?,
      skipReasons = [
        for (final item in (json['skipReasons'] as List? ?? const []))
          '${item['message']} · ${item['count']} 个',
      ],
      failures = [
        for (final item in (json['failures'] as List? ?? const []))
          '${item['path']} · ${item['message']}',
      ],
      current = json['current'] is Map<String, dynamic>
          ? WebDavHlsStatus.fromJson(json['current'] as Map<String, dynamic>)
          : null;

  final String id, status;
  final int directories,
      videos,
      reused,
      total,
      succeeded,
      failed,
      skipped,
      cancelled;
  final String? error;
  final List<String> skipReasons, failures;
  final WebDavHlsStatus? current;

  bool get scanning => status == 'scanning';
  bool get polling => scanning || status == 'running' || status == 'pausing';
  bool get canScanAgain =>
      status == 'completed' || status == 'failed' || status == 'cancelled';

  String get label => switch (status) {
    'scanning' => '正在扫描',
    'ready' => '扫描完成',
    'running' => '正在转换',
    'pausing' => '暂停中 · 当前视频处理完后暂停',
    'paused' => '已暂停',
    'completed' => total == 0 ? '扫描完成' : '转换完成',
    'cancelled' => '已终止',
    _ => '任务失败',
  };
}
