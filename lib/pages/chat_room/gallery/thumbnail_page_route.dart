/// A page that opens out of a thumbnail and fills the window, such as the
/// video player, the way an image of the gallery does.
library;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_route.dart';

/// The route of a page that grows out of the thumbnail of [messageId] in
/// [thumbnails] and shrinks back into it, as the gallery's images do: what
/// the page marks with [ThumbnailPageTarget] moves between the thumbnail
/// and its place, and the page shows as much around it as the way has
/// opened up. A page without such a mark, or a thumbnail out of view, fades
/// in and out instead.
class ThumbnailPageRoute<T> extends GalleryRoute<T> {
  ThumbnailPageRoute({
    required super.builder,
    required super.motion,
    required this.messageId,
    super.thumbnails,
    this.badge,
    super.settings,
  });

  final String messageId;

  /// What the thumbnail shows in its bottom end corner, [thumbnailBadgeInset]
  /// in from its edges, such as a video's duration. It rides that corner of
  /// the picture on the way and fades as the page comes in, since the page
  /// has no such corner.
  final Widget? badge;

  /// What draws the page on its way, and so knows where it is.
  _RenderThumbnailFlight? _flight;

  /// What the page marks as the thumbnail's counterpart.
  _RenderThumbnailPageTarget? _target;
  CurvedAnimation? _progress;

  @override
  void install() {
    super.install();
    _progress = GalleryRoute.flightProgress(animation!);
    animation!.addStatusListener(_handleStatus);
  }

  @override
  TickerFuture didPush() {
    // The thumbnail is on its way here, and is back once the page is gone.
    thumbnails?.hideOnly(messageId);
    return super.didPush();
  }

  void _handleStatus(AnimationStatus status) {
    if (status.isDismissed) {
      thumbnails?.hideOnly(null);
    }
  }

  @override
  void dispose() {
    animation?.removeStatusListener(_handleStatus);
    _progress?.dispose();
    // A page taken away without its way out leaves no thumbnail hidden.
    thumbnails?.hideOnly(null);
    super.dispose();
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final flight = _ThumbnailFlight(
      route: this,
      progress: _progress!,
      child: child,
    );
    final badge = this.badge;
    if (badge == null) {
      return flight;
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        flight,
        IgnorePointer(
          child: _BadgeFlight(route: this, progress: _progress!, child: badge),
        ),
      ],
    );
  }
}

/// How far a [ThumbnailPageRoute.badge] sits in from the edges of its
/// thumbnail.
const double thumbnailBadgeInset = 4;

/// Marks what a page of a [ThumbnailPageRoute] shows in place of the
/// thumbnail it opens from, such as a video's frame: that is what grows out
/// of the thumbnail. Elsewhere it is just [child].
class ThumbnailPageTarget extends SingleChildRenderObjectWidget {
  const ThumbnailPageTarget({super.key, super.child});

  static ThumbnailPageRoute<Object?>? _routeOf(BuildContext context) =>
      switch (ModalRoute.of(context)) {
        final ThumbnailPageRoute<Object?> route => route,
        _ => null,
      };

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderThumbnailPageTarget(_routeOf(context));

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderThumbnailPageTarget).route = _routeOf(context);
  }
}

class _RenderThumbnailPageTarget extends RenderProxyBox {
  _RenderThumbnailPageTarget(this._route);

  ThumbnailPageRoute<Object?>? _route;
  set route(ThumbnailPageRoute<Object?>? value) {
    if (value == _route) {
      return;
    }
    _unregister();
    _route = value;
    if (attached) {
      _route?._target = this;
    }
  }

  void _unregister() {
    if (_route?._target == this) {
      _route?._target = null;
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    // The latest mark is the one the page shows, as one takes the place of
    // another when the page changes what it shows.
    _route?._target = this;
  }

  @override
  void detach() {
    _unregister();
    super.detach();
  }
}

/// Between the thumbnail and the page, in the coordinates of the page.
@immutable
class _Flight {
  /// Where all of what the page marks would be when it shows as the
  /// thumbnail, which may crop it.
  final Rect thumbnailTarget;

  /// The thumbnail's own box, where its badge is.
  final Rect thumbnailBox;

  /// What the thumbnail shows of it.
  final Rect thumbnailClip;
  final BorderRadius thumbnailRadius;

  /// Where the page shows what it marks.
  final Rect target;

  const _Flight({
    required this.thumbnailTarget,
    required this.thumbnailBox,
    required this.thumbnailClip,
    required this.thumbnailRadius,
    required this.target,
  });
}

class _ThumbnailFlight extends SingleChildRenderObjectWidget {
  const _ThumbnailFlight({
    required this.route,
    required this.progress,
    super.child,
  });

  final ThumbnailPageRoute<Object?> route;
  final Animation<double> progress;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderThumbnailFlight(route, progress);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderThumbnailFlight renderObject,
  ) {
    renderObject
      ..route = route
      ..progress = progress;
  }
}

/// Draws the page on its way: moved and cut to where it is between the
/// thumbnail and the window. Only paint changes, so the page lays out once
/// and moving it costs no rebuild. Pointers reach the page only once it is
/// in place.
class _RenderThumbnailFlight extends RenderProxyBox {
  _RenderThumbnailFlight(this.route, this._progress);

  ThumbnailPageRoute<Object?> route;

  Animation<double> _progress;
  set progress(Animation<double> value) {
    if (value == _progress) {
      return;
    }
    if (attached) {
      _progress.removeListener(markNeedsPaint);
      value.addListener(markNeedsPaint);
    }
    _progress = value;
    markNeedsPaint();
  }

  /// What the last frame drew: the page moved by [_transform] and cut to
  /// [_clip], or faded to [_alpha], or neither once it is in place.
  Matrix4? _transform;
  RRect? _clip;
  int? _alpha;

  final LayerHandle<ClipRRectLayer> _clipLayer = LayerHandle();
  final LayerHandle<TransformLayer> _transformLayer = LayerHandle();
  final LayerHandle<OpacityLayer> _opacityLayer = LayerHandle();

  bool get _isInPlace => route.animation?.isCompleted ?? true;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress.addListener(markNeedsPaint);
    route._flight = this;
  }

  @override
  void detach() {
    _progress.removeListener(markNeedsPaint);
    if (route._flight == this) {
      route._flight = null;
    }
    super.detach();
  }

  @override
  void dispose() {
    _releaseLayers();
    super.dispose();
  }

  void _releaseLayers() {
    _clipLayer.layer = null;
    _transformLayer.layer = null;
    _opacityLayer.layer = null;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (_isInPlace) {
      return super.hitTest(result, position: position);
    }
    if (!size.contains(position)) {
      return false;
    }
    result.add(BoxHitTestEntry(this, position));
    return true;
  }

  /// Where the page last showed what it marks. A page that stops showing
  /// it, as a player that turns out unable to play, keeps on its way from
  /// there rather than jump to a fade.
  Rect? _lastTarget;

  Rect? _measureTarget() {
    final page = child;
    final target = route._target;
    if (page == null || target == null || !target.attached || !target.hasSize) {
      return _lastTarget;
    }
    final rect = MatrixUtils.transformRect(
      // Where the page lays it out, not where the page was last drawn.
      target.getTransformTo(page),
      Offset.zero & target.size,
    );
    return rect.isEmpty ? _lastTarget : _lastTarget = rect;
  }

  /// Measured as it is painted, since the page may show something else by
  /// now, and the list below may have moved the thumbnail.
  _Flight? _measureFlight() {
    final targetRect = _measureTarget();
    final place = route.thumbnails?.placeOf(route.messageId);
    if (targetRect == null || place == null) {
      return null;
    }
    final fromGlobal = globalToLocal(Offset.zero);
    final thumbnailTarget = place.imageRect(targetRect.size).shift(fromGlobal);
    final thumbnailClip = place.visible
        .shift(fromGlobal)
        .intersect(thumbnailTarget)
        .intersect(Offset.zero & size);
    if (thumbnailClip.width <= 0 || thumbnailClip.height <= 0) {
      return null;
    }
    return _Flight(
      thumbnailTarget: thumbnailTarget,
      thumbnailBox: place.box.shift(fromGlobal),
      thumbnailClip: thumbnailClip,
      thumbnailRadius: place.borderRadius,
      target: targetRect,
    );
  }

  RRect _clipAt(_Flight flight, double t) => BorderRadius.lerp(
    flight.thumbnailRadius,
    BorderRadius.zero,
    t,
  )!.toRRect(Rect.lerp(flight.thumbnailClip, Offset.zero & size, t)!);

  /// Where the badge of the thumbnail is to be framed and cut at [t] on the
  /// way, or null when the page fades rather than moves.
  ({Rect frame, RRect clip})? _badgeFrameAt(double t) {
    final flight = _measureFlight();
    if (flight == null) {
      return null;
    }
    return (
      frame: Rect.lerp(flight.thumbnailBox, flight.target, t)!,
      clip: _clipAt(flight, t),
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    _transform = null;
    _clip = null;
    _alpha = null;
    if (_isInPlace) {
      _releaseLayers();
      super.paint(context, offset);
      return;
    }
    final t = _progress.value;
    final flight = _measureFlight();
    if (flight == null) {
      final alpha = _alpha = (t * 255).round();
      _clipLayer.layer = null;
      _transformLayer.layer = null;
      _opacityLayer.layer = context.pushOpacity(
        offset,
        alpha,
        super.paint,
        oldLayer: _opacityLayer.layer,
      );
      return;
    }
    _opacityLayer.layer = null;
    final clip = _clip = _clipAt(flight, t);
    final now = Rect.lerp(flight.thumbnailTarget, flight.target, t)!;
    final scale = now.width / flight.target.width;
    final translation = now.topLeft - flight.target.topLeft * scale;
    final transform = _transform = Matrix4.identity()
      ..translateByDouble(translation.dx, translation.dy, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1);
    _clipLayer.layer = context.pushClipRRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      clip,
      (context, offset) {
        _transformLayer.layer = context.pushTransform(
          needsCompositing,
          offset,
          transform,
          super.paint,
          oldLayer: _transformLayer.layer,
        );
      },
      oldLayer: _clipLayer.layer,
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    if (_transform case final painted?) {
      transform.multiply(painted);
    }
  }

  @override
  Rect? describeApproximatePaintClip(RenderObject child) => _clip?.outerRect;
}

class _BadgeFlight extends SingleChildRenderObjectWidget {
  const _BadgeFlight({
    required this.route,
    required this.progress,
    super.child,
  });

  final ThumbnailPageRoute<Object?> route;
  final Animation<double> progress;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderBadgeFlight(route, progress, Directionality.of(context));

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderBadgeFlight)
      ..route = route
      ..progress = progress
      ..textDirection = Directionality.of(context);
  }
}

/// Draws the thumbnail's badge on the way, in the corner of the picture as
/// the page draws it, cut as the page is cut and faded as the page comes
/// in. It reads the way from the page's [_RenderThumbnailFlight], which
/// lays out and paints before it.
class _RenderBadgeFlight extends RenderProxyBox {
  _RenderBadgeFlight(this.route, this._progress, this._textDirection);

  ThumbnailPageRoute<Object?> route;

  Animation<double> _progress;
  set progress(Animation<double> value) {
    if (value == _progress) {
      return;
    }
    if (attached) {
      _progress.removeListener(markNeedsPaint);
      value.addListener(markNeedsPaint);
    }
    _progress = value;
    markNeedsPaint();
  }

  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (value != _textDirection) {
      _textDirection = value;
      markNeedsPaint();
    }
  }

  /// What the last frame drew: the badge at [_badgeOffset], cut to [_clip]
  /// and faded to [_alpha], or nothing.
  Offset? _badgeOffset;
  RRect? _clip;
  int? _alpha;

  final LayerHandle<ClipRRectLayer> _clipLayer = LayerHandle();
  final LayerHandle<OpacityLayer> _opacityLayer = LayerHandle();

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    _progress.removeListener(markNeedsPaint);
    super.detach();
  }

  @override
  void dispose() {
    _releaseLayers();
    super.dispose();
  }

  void _releaseLayers() {
    _clipLayer.layer = null;
    _opacityLayer.layer = null;
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  void performLayout() {
    child?.layout(constraints.loosen(), parentUsesSize: true);
    size = constraints.biggest;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) => false;

  @override
  void paint(PaintingContext context, Offset offset) {
    _badgeOffset = null;
    _clip = null;
    _alpha = null;
    final badge = child;
    final isInPlace = route.animation?.isCompleted ?? true;
    final t = _progress.value;
    final way = isInPlace ? null : route._flight?._badgeFrameAt(t);
    if (badge == null || way == null) {
      _releaseLayers();
      return;
    }
    final frame = way.frame.deflate(thumbnailBadgeInset);
    final badgeOffset = _badgeOffset = Offset(switch (_textDirection) {
      TextDirection.ltr => frame.right - badge.size.width,
      TextDirection.rtl => frame.left,
    }, frame.bottom - badge.size.height);
    final clip = _clip = way.clip;
    final alpha = _alpha = ((1 - t) * 255).round();
    _clipLayer.layer = context.pushClipRRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      clip,
      (context, offset) {
        _opacityLayer.layer = context.pushOpacity(
          offset,
          alpha,
          (context, offset) => context.paintChild(badge, offset + badgeOffset),
          oldLayer: _opacityLayer.layer,
        );
      },
      oldLayer: _clipLayer.layer,
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    if (_badgeOffset case final painted?) {
      transform.translateByDouble(painted.dx, painted.dy, 0, 1);
    }
  }

  @override
  Rect? describeApproximatePaintClip(RenderObject child) => _clip?.outerRect;
}

_RenderThumbnailFlight? _flightAbove(RenderObject page) {
  for (RenderObject? node = page; node != null; node = node.parent) {
    if (node is _RenderThumbnailFlight) {
      return node;
    }
  }
  return null;
}

/// How opaque the [ThumbnailPageRoute] that [page] is on drew it last, out
/// of 255, when it faded it rather than moved it; null otherwise.
@visibleForTesting
int? thumbnailPageAlphaOf(RenderObject page) => _flightAbove(page)?._alpha;

/// What the [ThumbnailPageRoute] that [page] is on cut it to when it drew
/// it last, in the route's coordinates; null when it did not.
@visibleForTesting
RRect? thumbnailPageClipOf(RenderObject page) => _flightAbove(page)?._clip;

_RenderBadgeFlight? _badgeFlightAbove(RenderObject badge) {
  for (RenderObject? node = badge; node != null; node = node.parent) {
    if (node is _RenderBadgeFlight) {
      return node;
    }
  }
  return null;
}

/// How opaque the [ThumbnailPageRoute] drew the badge [badge] is in on its
/// way, out of 255; null when it did not draw it.
@visibleForTesting
int? thumbnailBadgeAlphaOf(RenderObject badge) =>
    _badgeFlightAbove(badge)?._alpha;

/// What the [ThumbnailPageRoute] cut the badge [badge] is in to on its way;
/// null when it did not draw it.
@visibleForTesting
RRect? thumbnailBadgeClipOf(RenderObject badge) =>
    _badgeFlightAbove(badge)?._clip;
