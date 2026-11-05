import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/avatar_crop.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/theme/app_theme.dart';

const double _maxZoom = 6;

/// Lets the user choose the square part of [image] to keep as an avatar,
/// previewed as the circle other people will see. Desktops get a dialog,
/// phones a full-screen dialog. Resolves to `null` when cancelled.
Future<AvatarCropRegion?> showAvatarCropDialog(
  BuildContext context, {
  required ui.Image image,
  required bool isAnimated,
}) {
  final isFullscreen = !isDesktopPlatform(Theme.of(context).platform);
  return showDialog<AvatarCropRegion>(
    context: context,
    // A stray click beside the dialog should not throw the framing away.
    barrierDismissible: false,
    builder: (context) => AvatarCropDialog(
      image: image,
      isAnimated: isAnimated,
      isFullscreen: isFullscreen,
    ),
  );
}

/// Which square of the image is kept, in the image's own pixels. Zoom 1 fits
/// the image's shorter side into the crop square; the square never leaves
/// the image, so the avatar has no empty corners.
@immutable
class AvatarCropGeometry {
  final Size imageSize;
  final Offset center;
  final double zoom;

  const AvatarCropGeometry._(this.imageSize, this.center, this.zoom);

  factory AvatarCropGeometry.centered(Size imageSize) =>
      AvatarCropGeometry._(imageSize, imageSize.center(Offset.zero), 1);

  double get side => imageSize.shortestSide / zoom;

  AvatarCropRegion get region => AvatarCropRegion(
    left: (center.dx - side / 2) / imageSize.width,
    top: (center.dy - side / 2) / imageSize.height,
    width: side / imageSize.width,
    height: side / imageSize.height,
  );

  /// Moves the image under a crop square [cropSide] logical pixels wide by
  /// [delta] on screen, so the image follows the finger.
  AvatarCropGeometry panned(Offset delta, double cropSide) =>
      _copyWith(center: center - delta / _screenScale(cropSide));

  /// Zooms while keeping the image point under [focalPoint] in place, given
  /// relative to the crop square's centre.
  AvatarCropGeometry zoomed(
    double newZoom,
    Offset focalPoint,
    double cropSide,
  ) {
    final imagePoint = center + focalPoint / _screenScale(cropSide);
    final zoom = newZoom.clamp(1.0, _maxZoom).toDouble();
    final newScale = cropSide / (imageSize.shortestSide / zoom);
    return _copyWith(center: imagePoint - focalPoint / newScale, zoom: zoom);
  }

  /// Where the whole image is drawn so that this geometry's square fills
  /// [cropRect].
  Rect imageRect(Rect cropRect) {
    final scale = _screenScale(cropRect.width);
    return (cropRect.center - center * scale) & imageSize * scale;
  }

  double _screenScale(double cropSide) => cropSide / side;

  AvatarCropGeometry _copyWith({Offset? center, double? zoom}) {
    final newZoom = zoom ?? this.zoom;
    final halfSide = imageSize.shortestSide / newZoom / 2;
    final newCenter = center ?? this.center;
    return AvatarCropGeometry._(
      imageSize,
      Offset(
        newCenter.dx.clamp(halfSide, imageSize.width - halfSide),
        newCenter.dy.clamp(halfSide, imageSize.height - halfSide),
      ),
      newZoom,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AvatarCropGeometry &&
      other.imageSize == imageSize &&
      other.center == center &&
      other.zoom == zoom;

  @override
  int get hashCode => Object.hash(imageSize, center, zoom);
}

/// The crop editor: the image to drag and zoom, a zoom slider, and Cancel and
/// Done, laid out as a dialog or a full-screen dialog.
class AvatarCropDialog extends StatefulWidget {
  final ui.Image image;
  final bool isAnimated;
  final bool isFullscreen;

  const AvatarCropDialog({
    super.key,
    required this.image,
    required this.isAnimated,
    required this.isFullscreen,
  });

  @override
  State<AvatarCropDialog> createState() => _AvatarCropDialogState();
}

class _AvatarCropDialogState extends State<AvatarCropDialog> {
  /// The caller may dispose its handle as soon as the dialog resolves, while
  /// the closing animation still paints the image.
  late final ui.Image _image = widget.image.clone();
  late AvatarCropGeometry _geometry = AvatarCropGeometry.centered(
    Size(_image.width.toDouble(), _image.height.toDouble()),
  );

  @override
  void dispose() {
    _image.dispose();
    super.dispose();
  }

  void _update(AvatarCropGeometry geometry) {
    setState(() => _geometry = geometry);
  }

  void _setZoom(double zoom) {
    // The slider has no focal point, so it zooms about the crop's centre,
    // where the crop side does not matter.
    _update(_geometry.zoomed(zoom, Offset.zero, 1));
  }

  void _done() => Navigator.of(context).pop(_geometry.region);

  void _cancel() => Navigator.of(context).pop();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final viewport = _CropViewport(
      image: _image,
      geometry: _geometry,
      onChanged: _update,
    );
    final controls = _CropControls(
      zoom: _geometry.zoom,
      isAnimated: widget.isAnimated,
      onZoomChanged: _setZoom,
    );

    if (widget.isFullscreen) {
      return Dialog.fullscreen(
        child: Scaffold(
          appBar: AppBar(
            leading: IconButton(
              tooltip: l10n.cancel,
              icon: const Icon(Icons.close),
              onPressed: _cancel,
            ),
            title: Text(l10n.avatarCropTitle),
            actions: [
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: TextButton(onPressed: _done, child: Text(l10n.done)),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                Expanded(child: viewport),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                  child: controls,
                ),
              ],
            ),
          ),
        ),
      );
    }

    return AlertDialog(
      title: Text(l10n.avatarCropTitle),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Short windows shrink the square instead of overflowing.
            Flexible(
              child: AspectRatio(
                aspectRatio: 1,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: viewport,
                ),
              ),
            ),
            const SizedBox(height: 12),
            controls,
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: _cancel, child: Text(l10n.cancel)),
        FilledButton(onPressed: _done, child: Text(l10n.done)),
      ],
    );
  }
}

/// Shows the image behind a circular cut-out and turns drags, pinches,
/// trackpad gestures and scroll wheels into pans and zooms.
class _CropViewport extends StatefulWidget {
  final ui.Image image;
  final AvatarCropGeometry geometry;
  final ValueChanged<AvatarCropGeometry> onChanged;

  const _CropViewport({
    required this.image,
    required this.geometry,
    required this.onChanged,
  });

  @override
  State<_CropViewport> createState() => _CropViewportState();
}

class _CropViewportState extends State<_CropViewport> {
  static const double _margin = 24;

  double _gestureStartZoom = 1;
  bool _isDragging = false;

  Rect _cropRect(Size size) => Rect.fromCenter(
    center: size.center(Offset.zero),
    width: math.max(size.shortestSide - _margin * 2, 1),
    height: math.max(size.shortestSide - _margin * 2, 1),
  );

  void _onScaleUpdate(ScaleUpdateDetails details, Rect cropRect) {
    final cropSide = cropRect.width;
    final focalPoint = details.localFocalPoint - cropRect.center;
    widget.onChanged(
      widget.geometry
          .panned(details.focalPointDelta, cropSide)
          .zoomed(_gestureStartZoom * details.scale, focalPoint, cropSide),
    );
  }

  void _onPointerSignal(PointerSignalEvent event, Rect cropRect) {
    if (event is! PointerScrollEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (event) {
      final scroll = (event as PointerScrollEvent).scrollDelta.dy;
      final geometry = widget.geometry;
      widget.onChanged(
        geometry.zoomed(
          geometry.zoom * math.pow(2, -scroll / 240),
          event.localPosition - cropRect.center,
          cropRect.width,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return LayoutBuilder(
      builder: (context, constraints) {
        final cropRect = _cropRect(constraints.biggest);
        return Semantics(
          image: true,
          label: context.l10n.avatarCropPreview,
          child: Listener(
            onPointerSignal: (event) => _onPointerSignal(event, cropRect),
            child: MouseRegion(
              cursor: _isDragging
                  ? SystemMouseCursors.grabbing
                  : SystemMouseCursors.grab,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onScaleStart: (_) => setState(() {
                  _gestureStartZoom = widget.geometry.zoom;
                  _isDragging = true;
                }),
                onScaleUpdate: (details) => _onScaleUpdate(details, cropRect),
                onScaleEnd: (_) => setState(() => _isDragging = false),
                child: CustomPaint(
                  size: Size.infinite,
                  painter: _CropPainter(
                    image: widget.image,
                    imageRect: widget.geometry.imageRect(cropRect),
                    cropRect: cropRect,
                    background: colorScheme.surfaceContainerHighest,
                    scrim: ScrimColors.of(context).strong,
                    outline: colorScheme.primary,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CropPainter extends CustomPainter {
  final ui.Image image;
  final Rect imageRect;
  final Rect cropRect;
  final Color background;
  final Color scrim;
  final Color outline;

  const _CropPainter({
    required this.image,
    required this.imageRect,
    required this.cropRect,
    required this.background,
    required this.scrim,
    required this.outline,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    canvas
      ..clipRect(bounds)
      ..drawRect(bounds, Paint()..color = background);
    paintImage(
      canvas: canvas,
      rect: imageRect,
      image: image,
      fit: BoxFit.fill,
      filterQuality: FilterQuality.medium,
    );
    final outside = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(bounds)
      ..addOval(cropRect);
    canvas
      ..drawPath(outside, Paint()..color = scrim)
      ..drawOval(
        cropRect,
        Paint()
          ..color = outline
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
  }

  @override
  bool shouldRepaint(_CropPainter oldDelegate) =>
      oldDelegate.image != image ||
      oldDelegate.imageRect != imageRect ||
      oldDelegate.cropRect != cropRect ||
      oldDelegate.background != background ||
      oldDelegate.scrim != scrim ||
      oldDelegate.outline != outline;
}

class _CropControls extends StatelessWidget {
  final double zoom;
  final bool isAnimated;
  final ValueChanged<double> onZoomChanged;

  const _CropControls({
    required this.zoom,
    required this.isAnimated,
    required this.onZoomChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final noteStyle = textTheme.bodySmall?.copyWith(
      color: colorScheme.onSurfaceVariant,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            IconButton(
              tooltip: l10n.avatarCropZoomOut,
              icon: const Icon(Icons.zoom_out),
              onPressed: zoom > 1 ? () => onZoomChanged(zoom / 1.25) : null,
            ),
            Expanded(
              child: Slider(
                value: zoom,
                min: 1,
                max: _maxZoom,
                semanticFormatterCallback: (value) =>
                    l10n.avatarCropZoomValue(value.toStringAsFixed(1)),
                onChanged: onZoomChanged,
              ),
            ),
            IconButton(
              tooltip: l10n.avatarCropZoomIn,
              icon: const Icon(Icons.zoom_in),
              onPressed: zoom < _maxZoom
                  ? () => onZoomChanged(zoom * 1.25)
                  : null,
            ),
          ],
        ),
        Text(
          l10n.avatarCropHint,
          textAlign: TextAlign.center,
          style: noteStyle,
        ),
        if (isAnimated) ...[
          const SizedBox(height: 4),
          Text(
            l10n.avatarCropAnimatedNote,
            textAlign: TextAlign.center,
            style: noteStyle,
          ),
        ],
      ],
    );
  }
}
