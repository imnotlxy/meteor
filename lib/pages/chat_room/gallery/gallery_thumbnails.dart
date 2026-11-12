/// The small copies of images that a list shows, as the gallery needs to
/// know them: where each one is, so that an opened image grows out of its
/// thumbnail and shrinks back into it, and a way to leave that thumbnail
/// unpainted for as long as the gallery shows the image instead.
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// Where a thumbnail is on screen, in global coordinates.
@immutable
class GalleryThumbnailPlace {
  /// The thumbnail's whole box, also what its scrolling list cuts off.
  final Rect box;

  /// The part of [box] that its scrolling lists show. Never empty.
  final Rect visible;
  final BoxFit fit;
  final BorderRadius borderRadius;

  const GalleryThumbnailPlace({
    required this.box,
    required this.visible,
    required this.fit,
    required this.borderRadius,
  });

  /// Where the whole of an image of [imageSize] would be, of which [box]
  /// shows everything or, when it crops, the middle.
  Rect imageRect(Size imageSize) {
    final widthScale = box.width / imageSize.width;
    final heightScale = box.height / imageSize.height;
    final scale = fit == BoxFit.cover
        ? math.max(widthScale, heightScale)
        : math.min(widthScale, heightScale);
    return Rect.fromCenter(
      center: box.center,
      width: imageSize.width * scale,
      height: imageSize.height * scale,
    );
  }
}

/// The thumbnails under one [GalleryThumbnailScope], by message.
class GalleryThumbnails {
  final Map<String, _GalleryThumbnailState> _shown = {};
  String? _hiddenMessageId;

  /// Where the thumbnail of [messageId] is, or null when none of it can be
  /// seen: it is not built, or scrolled out of its list.
  GalleryThumbnailPlace? placeOf(String messageId) {
    final thumbnail = _shown[messageId];
    final box = thumbnail?.context.findRenderObject();
    if (thumbnail == null ||
        box is! RenderBox ||
        !box.attached ||
        !box.hasSize) {
      return null;
    }
    final rect = _globalRect(box);
    var visible = rect;
    for (
      var viewport = RenderAbstractViewport.maybeOf(box);
      viewport != null;
      viewport = RenderAbstractViewport.maybeOf(viewport.parent)
    ) {
      if (viewport case final RenderBox viewportBox) {
        visible = visible.intersect(_globalRect(viewportBox));
      }
    }
    if (visible.width <= 0 || visible.height <= 0) {
      return null;
    }
    return GalleryThumbnailPlace(
      box: rect,
      visible: visible,
      fit: thumbnail.widget.fit,
      borderRadius: thumbnail.widget.borderRadius,
    );
  }

  /// The picture that the thumbnail of [messageId] paints now, which is the
  /// caller's to dispose of, or null when it paints none. Nothing is decoded
  /// for it.
  ui.Image? pictureOf(String messageId) {
    ui.Image? picture;
    void visit(RenderObject renderObject) {
      if (picture != null) {
        return;
      }
      if (renderObject is RenderImage) {
        picture = renderObject.image?.clone();
        return;
      }
      renderObject.visitChildren(visit);
    }

    _shown[messageId]?.context.findRenderObject()?.visitChildren(visit);
    return picture;
  }

  static Rect _globalRect(RenderBox box) =>
      box.localToGlobal(Offset.zero) & box.size;

  /// Leaves the thumbnail of [messageId] unpainted, and paints the one left
  /// out before again. Null paints them all.
  ///
  /// This only repaints, so it may be called at any time but during paint.
  void hideOnly(String? messageId) {
    if (_hiddenMessageId == messageId) {
      return;
    }
    final previous = _shown[_hiddenMessageId];
    _hiddenMessageId = messageId;
    previous?._applyHidden();
    _shown[messageId]?._applyHidden();
  }

  void _add(_GalleryThumbnailState thumbnail) =>
      _shown[thumbnail.widget.messageId] = thumbnail;

  void _remove(String messageId, _GalleryThumbnailState thumbnail) {
    if (_shown[messageId] == thumbnail) {
      _shown.remove(messageId);
    }
  }
}

/// Makes the [GalleryThumbnail]s below it known to [thumbnails].
class GalleryThumbnailScope extends InheritedWidget {
  final GalleryThumbnails thumbnails;

  const GalleryThumbnailScope({
    super.key,
    required this.thumbnails,
    required super.child,
  });

  @override
  bool updateShouldNotify(GalleryThumbnailScope oldWidget) => false;
}

/// Marks [child] as the thumbnail the gallery opens the image of
/// [messageId] from. Outside a [GalleryThumbnailScope] it is just [child].
class GalleryThumbnail extends StatefulWidget {
  final String messageId;

  /// How [child] fits the image into its box: [BoxFit.cover] when it crops,
  /// [BoxFit.contain] when it shows all of it.
  final BoxFit fit;
  final BorderRadius borderRadius;
  final Widget child;

  const GalleryThumbnail({
    super.key,
    required this.messageId,
    required this.child,
    this.fit = BoxFit.contain,
    this.borderRadius = BorderRadius.zero,
  });

  @override
  State<GalleryThumbnail> createState() => _GalleryThumbnailState();
}

class _GalleryThumbnailState extends State<GalleryThumbnail> {
  GalleryThumbnails? _thumbnails;

  bool get _isHidden => _thumbnails?._hiddenMessageId == widget.messageId;

  @override
  void initState() {
    super.initState();
    // The scope never changes what it holds, so there is nothing to depend
    // on, and rows are spared a rebuild.
    _thumbnails = context
        .getInheritedWidgetOfExactType<GalleryThumbnailScope>()
        ?.thumbnails;
    _thumbnails?._add(this);
  }

  @override
  void didUpdateWidget(covariant GalleryThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.messageId != widget.messageId) {
      _thumbnails?._remove(oldWidget.messageId, this);
      _thumbnails?._add(this);
    }
  }

  @override
  void dispose() {
    _thumbnails?._remove(widget.messageId, this);
    super.dispose();
  }

  void _applyHidden() {
    final renderObject = context.findRenderObject();
    if (renderObject is _RenderPaintGate) {
      renderObject.isHidden = _isHidden;
    }
  }

  @override
  Widget build(BuildContext context) =>
      _PaintGate(isHidden: _isHidden, child: widget.child);
}

/// Skips painting its child while hidden, and keeps its size, hit testing
/// and semantics. Unlike an opacity it switches without a rebuild.
class _PaintGate extends SingleChildRenderObjectWidget {
  final bool isHidden;

  const _PaintGate({required this.isHidden, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPaintGate(isHidden);

  @override
  void updateRenderObject(BuildContext context, _RenderPaintGate renderObject) {
    renderObject.isHidden = isHidden;
  }
}

class _RenderPaintGate extends RenderProxyBox {
  _RenderPaintGate(this._isHidden);

  bool _isHidden;
  bool get isHidden => _isHidden;
  set isHidden(bool value) {
    if (_isHidden == value) {
      return;
    }
    _isHidden = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!_isHidden) {
      super.paint(context, offset);
    }
  }
}

/// Whether [renderObject], which is a [GalleryThumbnail]'s, leaves it
/// unpainted.
@visibleForTesting
bool isGalleryThumbnailHidden(RenderObject renderObject) =>
    (renderObject as _RenderPaintGate).isHidden;
