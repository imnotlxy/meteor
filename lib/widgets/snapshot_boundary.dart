import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// Keeps what [child] last put on screen at hand as a picture, so that
/// something that goes away at once can still be seen leaving: its widgets
/// are gone with everything they listen to and do, and only the picture
/// fades.
class SnapshotBoundary extends SingleChildRenderObjectWidget {
  const SnapshotBoundary({required super.child, super.key});

  /// The picture of what the boundary with [key] showed in the last frame,
  /// at the screen's resolution; null when it has not been on screen. The
  /// caller disposes it.
  static ui.Image? capture(GlobalKey key) {
    final context = key.currentContext;
    final boundary = context?.findRenderObject();
    if (context == null || boundary is! _RenderSnapshotBoundary) {
      return null;
    }
    return boundary.capture(MediaQuery.devicePixelRatioOf(context));
  }

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderSnapshotBoundary();
}

class _RenderSnapshotBoundary extends RenderProxyBox {
  @override
  bool get isRepaintBoundary => true;

  /// Taken from the layer of the last frame, which is what is on screen even
  /// when this frame is about to change it.
  ui.Image? capture(double pixelRatio) {
    final layer = this.layer;
    if (!hasSize || size.isEmpty || layer is! OffsetLayer) {
      return null;
    }
    return layer.toImageSync(Offset.zero & size, pixelRatio: pixelRatio);
  }
}

/// A picture from [SnapshotBoundary.capture] fading out over what replaced
/// it, which no pointer reaches through it while it is there unless
/// [letsPointersThrough].
class LeavingPicture extends StatelessWidget {
  const LeavingPicture({
    required this.image,
    required this.opacity,
    this.scale,
    this.letsPointersThrough = true,
    super.key,
  });

  final ui.Image image;
  final Animation<double> opacity;

  /// How large the picture is drawn, around its center; as it was if null.
  final Animation<double>? scale;
  final bool letsPointersThrough;

  @override
  Widget build(BuildContext context) {
    final scale = this.scale;
    final faded = FadeTransition(
      opacity: opacity,
      child: RawImage(image: image, fit: BoxFit.fill),
    );
    final picture = scale == null
        ? faded
        : ScaleTransition(scale: scale, child: faded);
    if (letsPointersThrough) {
      return IgnorePointer(child: picture);
    }
    // Neither a pointer nor a screen reader gets at what is below before it
    // is gone.
    return BlockSemantics(child: AbsorbPointer(child: picture));
  }
}
