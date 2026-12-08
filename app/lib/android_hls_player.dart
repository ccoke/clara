import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'capsule_video_layout.dart';

/// Android HLS playback with a fresh, conservative initial bandwidth estimate.
class AndroidHlsPlayer extends StatefulWidget {
  const AndroidHlsPlayer({
    required this.url,
    required this.onError,
    this.onFirstFrame,
    this.originalCacheKey,
    this.initialPosition = Duration.zero,
    this.suspended = false,
    this.resumePosition,
    this.onPosition,
    this.onStartupProgress,
    super.key,
  });

  final Uri url;
  final VoidCallback onError;
  final ValueChanged<Duration>? onFirstFrame;
  final String? originalCacheKey;
  final Duration initialPosition;
  final bool suspended;
  final Duration? resumePosition;
  final ValueChanged<Duration>? onPosition;
  final ValueChanged<double?>? onStartupProgress;

  @override
  State<AndroidHlsPlayer> createState() => _AndroidHlsPlayerState();
}

class _AndroidHlsPlayerState extends State<AndroidHlsPlayer>
    with WidgetsBindingObserver {
  static const _channelName = 'clara/hls-player';
  static const _manager = MethodChannel(_channelName);
  MethodChannel? _channel;
  Timer? _startupTimeout;
  int? _textureId;
  bool _firstFrame = false;
  bool _playing = false;
  bool _buffering = false;
  bool _failed = false;
  double _aspectRatio = 1;
  int _quarterTurns = 0;
  double _duration = 0;
  double _position = 0;
  double? _dragPosition;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _armStartupTimeout();
    unawaited(_start());
  }

  void _armStartupTimeout() {
    _startupTimeout?.cancel();
    _startupTimeout = Timer(const Duration(seconds: 15), _fail);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_firstFrame || _failed) return;
    if (state == AppLifecycleState.resumed) {
      _armStartupTimeout();
    } else if (state == AppLifecycleState.paused) {
      _startupTimeout?.cancel();
    }
  }

  Future<void> _start() async {
    try {
      final id = await _manager.invokeMethod<int>(
        widget.originalCacheKey == null ? 'create' : 'createOriginal',
        widget.originalCacheKey == null
            ? widget.url.toString()
            : {
                'url': widget.url.toString(),
                'cacheKey': widget.originalCacheKey,
              },
      );
      if (id == null) throw StateError('无法创建视频播放器');
      if (!mounted || _failed) {
        await _disposeNative(id);
        return;
      }
      final channel = MethodChannel('$_channelName/$id');
      channel.setMethodCallHandler(_onNativeEvent);
      setState(() {
        _textureId = id;
        _channel = channel;
      });
      await channel.invokeMethod<void>(
        'start',
        widget.initialPosition == Duration.zero &&
                !widget.suspended &&
                widget.originalCacheKey == null
            ? null
            : {
                'position': widget.initialPosition.inMilliseconds,
                'play': !widget.suspended,
              },
      );
    } catch (_) {
      _fail();
    }
  }

  Future<void> _onNativeEvent(MethodCall event) async {
    if (!mounted || _failed) return;
    if (event.method == 'error') {
      _fail();
      return;
    }
    if (event.method != 'state' || event.arguments is! Map) return;
    final data = event.arguments as Map;
    final width = (data['width'] as num).toDouble();
    final height = (data['height'] as num).toDouble();
    final duration = (data['duration'] as num).toDouble();
    final rotation = (data['rotation'] as int);
    final displayAspectRatio = (data['displayAspectRatio'] as num?)?.toDouble();
    final position = (data['position'] as num).toDouble();
    final firstFrameMs = data['firstFrameMs'] as int?;
    final firstFrameArrived = !_firstFrame && firstFrameMs != null;
    setState(() {
      _firstFrame = firstFrameMs != null;
      _playing = data['playing'] == true;
      _buffering = data['buffering'] == true;
      _duration = duration;
      _position = position;
      _quarterTurns = rotation % 90 == 0 ? rotation ~/ 90 : 0;
      if (width > 0 && height > 0) {
        _aspectRatio =
            displayAspectRatio ??
            (_quarterTurns.isOdd ? height / width : width / height);
      }
    });
    widget.onPosition?.call(Duration(milliseconds: position.round()));
    if (!_firstFrame && widget.onStartupProgress != null) {
      final buffered = (data['bufferedPosition'] as num?)?.toDouble();
      final target = (duration - position).clamp(0, 2000);
      widget.onStartupProgress?.call(
        buffered != null && target > 0
            ? ((buffered - position) / target).clamp(0.0, 0.99)
            : null,
      );
    }
    if (firstFrameArrived) {
      _startupTimeout?.cancel();
      widget.onFirstFrame?.call(Duration(milliseconds: firstFrameMs));
    }
  }

  @override
  void didUpdateWidget(covariant AndroidHlsPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.resumePosition != null &&
        widget.resumePosition != oldWidget.resumePosition) {
      unawaited(_command('seek', widget.resumePosition!.inMilliseconds));
    }
    if (widget.suspended != oldWidget.suspended) {
      unawaited(_command('setPlaying', !widget.suspended));
    }
  }

  Future<void> _command(String method, [Object? arguments]) async {
    try {
      await _channel?.invokeMethod<void>(method, arguments);
    } on PlatformException {
      _fail();
    } on MissingPluginException {
      _fail();
    }
  }

  void _fail() {
    if (!mounted || _failed) return;
    _failed = true;
    _startupTimeout?.cancel();
    widget.onError();
  }

  static Future<void> _disposeNative(int id) async {
    try {
      await _manager.invokeMethod<void>('dispose', id);
    } on PlatformException {
      // The native engine might already be detached.
    } on MissingPluginException {
      // Engine teardown releases its remaining players.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _startupTimeout?.cancel();
    _channel?.setMethodCallHandler(null);
    if (_textureId case final id?) unawaited(_disposeNative(id));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final id = _textureId;
    return CapsuleVideoLayout(
      aspectRatio: _aspectRatio,
      video: Stack(
        fit: StackFit.expand,
        children: [
          if (id != null)
            RotatedBox(
              quarterTurns: _quarterTurns,
              child: Texture(textureId: id),
            ),
          if (!_firstFrame)
            const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(color: Colors.white),
                  SizedBox(height: 16),
                  Text('正在准备视频…', style: TextStyle(color: Colors.white)),
                ],
              ),
            )
          else
            Center(
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (_buffering && _playing)
                    const SizedBox.square(
                      dimension: 48,
                      child: CircularProgressIndicator(
                        color: Colors.white,
                        strokeWidth: 2,
                      ),
                    ),
                  IconButton.filledTonal(
                    tooltip: _playing ? '暂停' : '播放',
                    onPressed: () => unawaited(_command('toggle')),
                    icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
                  ),
                ],
              ),
            ),
        ],
      ),
      progress: !_firstFrame
          ? null
          : Slider(
              activeColor: Colors.red,
              value: (_dragPosition ?? _position).clamp(0, _duration),
              max: _duration > 0 ? _duration : 1,
              onChanged: _duration > 0
                  ? (value) => setState(() => _dragPosition = value)
                  : null,
              onChangeEnd: (value) {
                setState(() {
                  _position = value;
                  _dragPosition = null;
                });
                unawaited(_command('seek', value.round()));
              },
            ),
    );
  }
}
