import 'package:flutter/widgets.dart';

/// Reserves a bottom control area separately from the fitted video image.
class CapsuleVideoLayout extends StatelessWidget {
  const CapsuleVideoLayout({
    super.key,
    required this.aspectRatio,
    required this.video,
    this.progress,
  });

  final double aspectRatio;
  final Widget video;
  final Widget? progress;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Expanded(
        child: Center(
          child: AspectRatio(aspectRatio: aspectRatio, child: video),
        ),
      ),
      if (progress case final control?)
        SafeArea(
          top: false,
          minimum: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: control,
        ),
    ],
  );
}
