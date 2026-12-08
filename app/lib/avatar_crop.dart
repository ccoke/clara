import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

class AvatarCropPage extends StatefulWidget {
  const AvatarCropPage({required this.path, super.key});

  final String path;

  @override
  State<AvatarCropPage> createState() => _AvatarCropPageState();
}

class _AvatarCropPageState extends State<AvatarCropPage> {
  static const _outputSize = 512;
  static const _maxDecodeEdge = 4096;
  static const _maxZoom = 4.0;

  ui.Image? _image;
  String? _error;
  bool _saving = false;
  double _zoom = 1;
  Offset _center = Offset.zero;
  double _gestureZoom = 1;
  Offset _gestureAnchor = Offset.zero;

  @override
  void initState() {
    super.initState();
    _loadImage();
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Future<void> _loadImage() async {
    try {
      final buffer = await ui.ImmutableBuffer.fromFilePath(widget.path);
      try {
        final descriptor = await ui.ImageDescriptor.encoded(buffer);
        try {
          final size = math.max(descriptor.width, descriptor.height);
          final resize = size > _maxDecodeEdge;
          final codec = await descriptor.instantiateCodec(
            targetWidth: resize && descriptor.width == size
                ? _maxDecodeEdge
                : null,
            targetHeight: resize && descriptor.height == size
                ? _maxDecodeEdge
                : null,
          );
          try {
            final frame = await codec.getNextFrame();
            if (!mounted) {
              frame.image.dispose();
              return;
            }
            setState(() {
              _image = frame.image;
              _center = Offset(frame.image.width / 2, frame.image.height / 2);
            });
          } finally {
            codec.dispose();
          }
        } finally {
          descriptor.dispose();
        }
      } finally {
        buffer.dispose();
      }
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取照片，请重新选择');
    }
  }

  double _sourceSide(double zoom) =>
      math.min(_image!.width, _image!.height) / zoom;

  Rect get _selection {
    final side = _sourceSide(_zoom);
    return Rect.fromCenter(center: _center, width: side, height: side);
  }

  void _setSelection(double zoom, Offset center) {
    final radius = _sourceSide(zoom) / 2;
    setState(() {
      _zoom = zoom;
      _center = Offset(
        center.dx.clamp(radius, _image!.width - radius),
        center.dy.clamp(radius, _image!.height - radius),
      );
    });
  }

  Offset _fromViewportCenter(Offset point, double viewportSide) =>
      point / viewportSide - const Offset(0.5, 0.5);

  void _startGesture(ScaleStartDetails details, double side) {
    _gestureZoom = _zoom;
    _gestureAnchor =
        _center +
        _fromViewportCenter(details.localFocalPoint, side) * _sourceSide(_zoom);
  }

  void _updateGesture(ScaleUpdateDetails details, double side) {
    final zoom = (_gestureZoom * details.scale).clamp(1.0, _maxZoom);
    final center =
        _gestureAnchor -
        _fromViewportCenter(details.localFocalPoint, side) * _sourceSide(zoom);
    _setSelection(zoom, center);
  }

  Future<void> _confirm() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawImageRect(
        _image!,
        _selection,
        Rect.fromLTWH(0, 0, _outputSize.toDouble(), _outputSize.toDouble()),
        Paint()..filterQuality = FilterQuality.high,
      );
      final picture = recorder.endRecording();
      try {
        final image = await picture.toImage(_outputSize, _outputSize);
        try {
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          if (png == null) throw StateError('Avatar encoding failed');
          if (mounted) Navigator.of(context).pop(Uint8List.sublistView(png));
        } finally {
          image.dispose();
        }
      } finally {
        picture.dispose();
      }
    } catch (_) {
      if (mounted) setState(() => _error = '无法裁剪照片，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    return PopScope(
      canPop: !_saving,
      child: Scaffold(
        appBar: AppBar(title: const Text('裁剪头像')),
        body: SafeArea(
          child: image == null
              ? Center(
                  child: _error == null
                      ? const CircularProgressIndicator()
                      : Text(_error!),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final side = math.min(
                      math.max(1.0, constraints.maxWidth - 32),
                      math.max(
                        120.0,
                        math.min(420.0, constraints.maxHeight - 168),
                      ),
                    );
                    return ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        Center(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(16),
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onScaleStart: _saving
                                  ? null
                                  : (details) => _startGesture(details, side),
                              onScaleUpdate: _saving
                                  ? null
                                  : (details) => _updateGesture(details, side),
                              child: Semantics(
                                label: '头像裁剪区域',
                                image: true,
                                child: CustomPaint(
                                  size: Size.square(side),
                                  painter: _CropPreview(image, _selection),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          '拖动照片调整位置，双指捏合缩放',
                          textAlign: TextAlign.center,
                        ),
                        Row(
                          children: [
                            const Icon(Icons.zoom_in),
                            Expanded(
                              child: Slider(
                                value: _zoom,
                                min: 1,
                                max: _maxZoom,
                                semanticFormatterCallback: (value) =>
                                    '${value.toStringAsFixed(1)} 倍',
                                onChanged: _saving
                                    ? null
                                    : (zoom) => _setSelection(zoom, _center),
                              ),
                            ),
                            IconButton(
                              tooltip: '重置裁剪',
                              icon: const Icon(Icons.restart_alt),
                              onPressed: _saving
                                  ? null
                                  : () => _setSelection(
                                      1,
                                      Offset(image.width / 2, image.height / 2),
                                    ),
                            ),
                          ],
                        ),
                        if (_error case final message?)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Text(
                              message,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          ),
                        FilledButton(
                          onPressed: _saving ? null : _confirm,
                          child: Text(_saving ? '正在裁剪…' : '使用此头像'),
                        ),
                      ],
                    );
                  },
                ),
        ),
      ),
    );
  }
}

class _CropPreview extends CustomPainter {
  const _CropPreview(this.image, this.selection);

  final ui.Image image;
  final Rect selection;

  @override
  void paint(Canvas canvas, Size size) {
    final viewport = Offset.zero & size;
    canvas.drawImageRect(
      image,
      selection,
      viewport,
      Paint()..filterQuality = FilterQuality.medium,
    );
    final mask = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(viewport)
      ..addOval(viewport);
    canvas.drawPath(mask, Paint()..color = Colors.black54);
    canvas.drawOval(
      viewport.deflate(0.75),
      Paint()
        ..color = Colors.white70
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_CropPreview oldDelegate) =>
      oldDelegate.image != image || oldDelegate.selection != selection;
}
