import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/linux_window_frame.dart';
import 'package:meteor/theme/content_colors.dart';

/// Tints the GNU/Linux GtkHeaderBar so it continues what is painted right
/// below it, following theme, accent and layout changes, an app bar tinted
/// by the content scrolled under it, dialogs dimming the screen, page
/// transitions and unlocking frame by frame.
///
/// After every frame it reads back the pixel the frame put in the middle of
/// the window's top edge and sends its color when it changed, so nothing is
/// read or sent while the screen is still. Reading the composed frame rather
/// than guessing from the widgets sees everything the way it is drawn:
/// barriers, pictures and painters that animate pages on their own. The
/// header bar is one color across the window; the middle stands for all of
/// it, as no layout puts two surfaces side by side there.
///
/// Until [isReady], the bar keeps the colors the runner restored from the
/// last run, since the theme or layout below may not be final yet.
class LinuxHeaderBarSync extends StatefulWidget {
  const LinuxHeaderBarSync({
    required this.isReady,
    required this.child,
    super.key,
  });

  final bool isReady;
  final Widget child;

  /// Whether the sync of [element] is still reading frames painted so far,
  /// whose colors it has not sent yet.
  @visibleForTesting
  static bool debugIsReading(Element element) =>
      ((element as StatefulElement).state as _LinuxHeaderBarSyncState)
          ._reading !=
      null;

  @override
  State<LinuxHeaderBarSync> createState() => _LinuxHeaderBarSyncState();
}

class _LinuxHeaderBarSyncState extends State<LinuxHeaderBarSync> {
  final _topEdge = GlobalKey(debugLabel: 'LinuxHeaderBarSync');
  LinuxHeaderBarColors? _sentColors;
  bool _isWatchingFrames = false;
  Future<void>? _reading;
  bool _hasFrameToRead = false;

  static bool get _isHeaderBarActive =>
      LinuxWindowFrame.state.value?.isHeaderBarActive == true;

  @override
  void initState() {
    super.initState();
    LinuxWindowFrame.state.addListener(_watchFrames);
    _watchFrames();
  }

  @override
  void dispose() {
    LinuxWindowFrame.state.removeListener(_watchFrames);
    super.dispose();
  }

  void _watchFrames() {
    if (_isWatchingFrames || !_isHeaderBarActive) {
      return;
    }
    _isWatchingFrames = true;
    SchedulerBinding.instance
      ..addPostFrameCallback(_afterFrame)
      ..ensureVisualUpdate();
  }

  void _afterFrame(Duration _) {
    if (!mounted || !_isHeaderBarActive) {
      _isWatchingFrames = false;
      return;
    }
    if (widget.isReady) {
      _hasFrameToRead = true;
      _reading ??= _readFrames();
    }
    SchedulerBinding.instance.addPostFrameCallback(_afterFrame);
  }

  /// Reads one frame at a time: frames painted while a read is under way
  /// are covered by reading the newest of them once it is done.
  Future<void> _readFrames() async {
    try {
      while (_hasFrameToRead && mounted) {
        _hasFrameToRead = false;
        final topEdge = _topEdge.currentContext?.findRenderObject();
        if (topEdge is! _RenderTopEdge) {
          return;
        }
        final painted = await topEdge.readMiddle(
          View.of(context).devicePixelRatio,
        );
        if (mounted && painted != null) {
          _send(painted);
        }
      }
    } finally {
      _reading = null;
    }
  }

  void _send(Color painted) {
    final colorScheme = Theme.of(context).colorScheme;
    // Where the frame leaves the window uncovered, the window would show
    // black; the theme's surface stands for it.
    final background = Color.alphaBlend(painted, colorScheme.surface);
    // What is below can be far from the theme's surfaces, such as the black
    // around an image in the gallery, which the title and buttons in the
    // theme's colors would vanish into; they turn to the other brightness
    // there.
    final isInverse =
        _contrast(colorScheme.onSurface, background) < _minimumContrast;
    final colors = LinuxHeaderBarColors(
      background: background,
      foreground: isInverse
          ? colorScheme.onInverseSurface
          : colorScheme.onSurface,
      secondaryForeground: isInverse
          ? colorScheme.outlineVariant
          : colorScheme.onSurfaceVariant,
      // The window buttons, which the GTK theme draws, follow the bar.
      isDark: (colorScheme.brightness == Brightness.dark) != isInverse,
    );
    if (colors == _sentColors) {
      return;
    }

    _sentColors = colors;
    unawaited(
      LinuxWindowFrame.setHeaderBarColors(colors).catchError((Object _) {
        _sentColors = null;
      }),
    );
  }

  /// What WCAG asks of the contrast of large text and of controls.
  static const _minimumContrast = 3.0;

  static double _contrast(Color a, Color b) {
    final (lighter, darker) = switch ((
      a.computeLuminance(),
      b.computeLuminance(),
    )) {
      (final x, final y) when x > y => (x, y),
      (final x, final y) => (y, x),
    };
    return (lighter + 0.05) / (darker + 0.05);
  }

  @override
  Widget build(BuildContext context) =>
      _TopEdge(key: _topEdge, child: widget.child);
}

/// Keeps what [child] paints in a layer of its own, so the last frame of it
/// can be read back.
class _TopEdge extends SingleChildRenderObjectWidget {
  const _TopEdge({required super.child, super.key});

  @override
  _RenderTopEdge createRenderObject(BuildContext context) => _RenderTopEdge();
}

class _RenderTopEdge extends RenderProxyBox {
  @override
  bool get isRepaintBoundary => true;

  /// The pixel the last frame shows in the middle of the top edge.
  ///
  /// Only that one pixel is rasterized again, from the layers of the last
  /// frame, which stay as they are until the next frame paints.
  Future<Color?> readMiddle(double pixelRatio) async {
    final layer = this.layer;
    if (!attached || !hasSize || size.isEmpty || layer is! OffsetLayer) {
      return null;
    }
    final pixel = 1 / pixelRatio;
    final image = await layer.toImage(
      Rect.fromLTWH(size.width / 2, 0, pixel, pixel),
      pixelRatio: pixelRatio,
    );
    try {
      final bytes = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (bytes == null) {
        return null;
      }
      return ContentColors.ofPixel(bytes);
    } finally {
      image.dispose();
    }
  }
}
