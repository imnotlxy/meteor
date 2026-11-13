import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Where the widget a menu belongs to is on screen, read live while the menu
/// is open so the menu can stay attached when the layout around it moves, for
/// example when the keyboard closes.
class MenuAnchorTracker {
  final Element _anchor;
  final Rect Function(RenderBox box) _rectOf;

  /// Where the anchor was when the menu opened.
  final Rect initialRect;
  Rect _lastRect;

  MenuAnchorTracker._(this._anchor, this._rectOf, this.initialRect)
    : _lastRect = initialRect;

  /// Tracks the render box of [context], or returns null when it has none
  /// laid out. [rectOf] turns that box into the rect the menu is placed
  /// around, by default its global bounds.
  static MenuAnchorTracker? maybeOf(
    BuildContext context, {
    Rect Function(RenderBox box) rectOf = globalRectOf,
  }) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) {
      return null;
    }
    return MenuAnchorTracker._(context as Element, rectOf, rectOf(box));
  }

  static Rect globalRectOf(RenderBox box) =>
      box.localToGlobal(Offset.zero) & box.size;

  /// The anchor's rect now, or where it last was once it left the tree.
  Rect get rect {
    // Menus read this while painting, which happens after the anchor is
    // deactivated but before it unmounts. findRenderObject asserts there even
    // though mounted is still true; the box is already detached by then.
    final box = _anchor.renderObject;
    if (box is RenderBox && box.attached && box.hasSize) {
      _lastRect = _rectOf(box);
    }
    return _lastRect;
  }

  /// How far the anchor moved since the menu opened.
  Offset get shift => rect.topLeft - initialRect.topLeft;
}

/// Sizes and places the parts of an [AnchoredOverlayLayout].
///
/// Sizing must not depend on the anchor; placing may, through [anchor],
/// whose rect is only final once the whole frame is laid out.
abstract class AnchoredOverlayDelegate {
  /// Placing reads this anchor, and is redone in every frame while it is set.
  final MenuAnchorTracker? anchor;

  /// Repaints [paintBehind] when it notifies.
  final Listenable? repaint;

  /// How large the children are, relative to their size, each grown from
  /// [growthOrigin]; at 1 when not given.
  final Animation<double>? growth;

  const AnchoredOverlayDelegate({this.anchor, this.repaint, this.growth});

  /// The point within an overlay of [size] that child [index], placed at
  /// [child], grows from, kept within the child. Its center by default.
  Offset growthOrigin(int index, Size size, Rect child) => child.center;

  /// The constraints of child [index] in an overlay of [size], after the
  /// children before it were laid out at [previousSizes].
  BoxConstraints constraintsForChild(
    int index,
    Size size,
    List<Size> previousSizes,
  );

  /// The top-left corner of every child within an overlay of [size].
  List<Offset> positionChildren(Size size, List<Size> childSizes);

  /// Paints under the children, at the same time they are placed.
  void paintBehind(Canvas canvas, Size size) {}

  bool shouldRelayout(covariant AnchoredOverlayDelegate oldDelegate);

  bool shouldRepaint(covariant AnchoredOverlayDelegate oldDelegate) => true;
}

/// Fills the overlay and places its children by [delegate] while painting,
/// once every layout of the frame is done, so a menu follows its anchor even
/// when the layout change that moved the anchor never relays out the menu's
/// route. While anchored it repaints in every frame the app draws anyway, as
/// `OverlayPortal.overlayChildLayoutBuilder` relays out, without scheduling
/// frames of its own.
class AnchoredOverlayLayout extends MultiChildRenderObjectWidget {
  final AnchoredOverlayDelegate delegate;

  const AnchoredOverlayLayout({
    super.key,
    required this.delegate,
    required super.children,
  });

  @override
  RenderAnchoredOverlayLayout createRenderObject(BuildContext context) {
    return RenderAnchoredOverlayLayout(delegate);
  }

  @override
  void updateRenderObject(
    BuildContext context,
    RenderAnchoredOverlayLayout renderObject,
  ) {
    renderObject.delegate = delegate;
  }
}

class _AnchoredOverlayParentData extends ContainerBoxParentData<RenderBox> {}

class RenderAnchoredOverlayLayout extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _AnchoredOverlayParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _AnchoredOverlayParentData> {
  RenderAnchoredOverlayLayout(this._delegate);

  AnchoredOverlayDelegate _delegate;
  set delegate(AnchoredOverlayDelegate value) {
    if (identical(value, _delegate)) return;
    final old = _delegate;
    _delegate = value;
    if (attached && old.repaint != value.repaint) {
      old.repaint?.removeListener(markNeedsPaint);
      value.repaint?.addListener(markNeedsPaint);
    }
    if (attached && old.growth != value.growth) {
      old.growth?.removeListener(markNeedsPaint);
      value.growth?.addListener(markNeedsPaint);
    }
    if (value.runtimeType != old.runtimeType || value.shouldRelayout(old)) {
      markNeedsLayout();
    } else if (value.shouldRepaint(old)) {
      markNeedsPaint();
    }
  }

  int? _repaintCallbackId;
  final List<LayerHandle<TransformLayer>> _growthLayers = [];

  // Following the anchor then only moves the children's layers instead of
  // repainting the route around the menu.
  @override
  bool get isRepaintBoundary => true;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _AnchoredOverlayParentData) {
      child.parentData = _AnchoredOverlayParentData();
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _delegate.repaint?.addListener(markNeedsPaint);
    _delegate.growth?.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    _delegate.repaint?.removeListener(markNeedsPaint);
    _delegate.growth?.removeListener(markNeedsPaint);
    if (_repaintCallbackId case final id?) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(id);
      _repaintCallbackId = null;
    }
    super.detach();
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  void performLayout() {
    size = constraints.biggest;
    final sizes = <Size>[];
    var child = firstChild;
    while (child != null) {
      child.layout(
        _delegate.constraintsForChild(sizes.length, size, sizes),
        parentUsesSize: true,
      );
      sizes.add(child.size);
      child = childAfter(child);
    }
    // Other render objects may not be read mid-layout, and the anchor may not
    // be laid out yet; an anchored menu is placed in paint instead.
    if (_delegate.anchor == null) {
      _placeChildren();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_delegate.anchor != null) {
      _placeChildren();
      _repaintCallbackId ??= SchedulerBinding.instance.scheduleFrameCallback(
        _repaintForAnchor,
        scheduleNewFrame: false,
      );
    }
    final canvas = context.canvas;
    canvas.save();
    canvas.translate(offset.dx, offset.dy);
    _delegate.paintBehind(canvas, size);
    canvas.restore();
    final children = getChildrenAsList();
    for (final (index, child) in children.indexed) {
      final childOffset = (child.parentData! as BoxParentData).offset;
      final transform = _growthTransform(index, child);
      if (transform == null) {
        _growthLayer(index).layer = null;
        context.paintChild(child, offset + childOffset);
        continue;
      }
      _growthLayer(index).layer = context.pushTransform(
        needsCompositing,
        offset,
        transform,
        (context, offset) => context.paintChild(child, offset + childOffset),
        oldLayer: _growthLayer(index).layer,
      );
    }
    for (final handle in _growthLayers.skip(children.length)) {
      handle.layer = null;
    }
  }

  LayerHandle<TransformLayer> _growthLayer(int index) {
    while (_growthLayers.length <= index) {
      _growthLayers.add(LayerHandle<TransformLayer>());
    }
    return _growthLayers[index];
  }

  /// How child [index] is scaled about its origin, in this box's
  /// coordinates, or null while it is at its full size.
  Matrix4? _growthTransform(int index, RenderBox child) {
    final scale = _delegate.growth?.value ?? 1;
    if (scale == 1) {
      return null;
    }
    final rect = (child.parentData! as BoxParentData).offset & child.size;
    final requested = _delegate.growthOrigin(index, size, rect);
    final origin = Offset(
      requested.dx.clamp(rect.left, rect.right),
      requested.dy.clamp(rect.top, rect.bottom),
    );
    return Matrix4.identity()
      ..translateByDouble(origin.dx, origin.dy, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1)
      ..translateByDouble(-origin.dx, -origin.dy, 0, 1);
  }

  @override
  void dispose() {
    for (final handle in _growthLayers) {
      handle.layer = null;
    }
    super.dispose();
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final growth = _growthTransform(_indexOf(child), child);
    if (growth != null) {
      transform.multiply(growth);
    }
    super.applyPaintTransform(child, transform);
  }

  int _indexOf(RenderBox child) => getChildrenAsList().indexOf(child);

  void _repaintForAnchor(Duration _) {
    _repaintCallbackId = null;
    markNeedsPaint();
  }

  void _placeChildren() {
    final children = getChildrenAsList();
    final offsets = _delegate.positionChildren(size, [
      for (final child in children) child.size,
    ]);
    var moved = false;
    for (var i = 0; i < children.length; i++) {
      final parentData = children[i].parentData! as _AnchoredOverlayParentData;
      if (parentData.offset != offsets[i]) {
        parentData.offset = offsets[i];
        moved = true;
      }
    }
    if (moved) {
      markNeedsSemanticsUpdate();
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final children = getChildrenAsList();
    for (var index = children.length - 1; index >= 0; index--) {
      final child = children[index];
      final childOffset = (child.parentData! as BoxParentData).offset;
      final growth = _growthTransform(index, child);
      final hit = result.addWithPaintTransform(
        transform: (growth ?? Matrix4.identity())
          ..translateByDouble(childOffset.dx, childOffset.dy, 0, 1),
        position: position,
        hitTest: (result, position) =>
            child.hitTest(result, position: position),
      );
      if (hit) {
        return true;
      }
    }
    return false;
  }
}

/// How small a menu starts out, relative to its size, as it grows from its
/// anchor.
const double menuHiddenScale = 0.8;

/// How a menu shown by [showAnchoredMenu] comes and goes.
///
/// It shows almost at once and then grows from its anchor over the rest of
/// the step, so the growth is seen rather than spent while the menu is still
/// nearly transparent; on its way out it fades and shrinks together.
class MenuMotion {
  const MenuMotion({required this.opacity, required this.scale});

  final Animation<double> opacity;

  /// From [menuHiddenScale] to 1, for [AnchoredOverlayDelegate.growth].
  final Animation<double> scale;
}

/// Shows the menu [builder] makes in a route of its own, without a barrier
/// color, that comes in over a short step and leaves over a shorter one,
/// moving as [MenuMotion] describes. Under reduced motion it comes and goes
/// at once.
///
/// Like any route, the menu takes neither pointers nor focus once it is on
/// its way out, so nothing in it can be chosen while it leaves.
Future<T?> showAnchoredMenu<T>({
  required BuildContext context,
  required Widget Function(BuildContext context, MenuMotion motion) builder,
}) {
  final motion = Motion.of(context);
  return Navigator.of(context, rootNavigator: true).push<T>(
    _AnchoredMenuRoute<T>(
      builder: builder,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      transitionDuration: motion.short3,
      reverseTransitionDuration: motion.short2,
    ),
  );
}

class _AnchoredMenuRoute<T> extends RawDialogRoute<T> {
  _AnchoredMenuRoute({
    required Widget Function(BuildContext context, MenuMotion motion) builder,
    required super.barrierLabel,
    required super.transitionDuration,
    required this.reverseTransitionDuration,
  }) : super(
         barrierDismissible: true,
         barrierColor: Colors.transparent,
         pageBuilder: (context, animation, secondaryAnimation) =>
             _SettlesUnderReducedMotion(
               child: Builder(
                 builder: (context) => builder(context, _motionOf(context)),
               ),
             ),
         // The menu moves only as its MenuMotion says; the default would
         // fade the whole route on top of that.
         transitionBuilder: (context, animation, secondaryAnimation, child) =>
             child,
       );

  /// The share of the way in over which the menu fades in.
  static const _fadeInShare = 0.25;

  @override
  Duration reverseTransitionDuration;

  /// Ends the way in or out where it is going and makes what remains of
  /// either instant, for reduced motion turned on while the menu is shown.
  void _settle() {
    final controller = this.controller;
    if (controller == null) return;
    reverseTransitionDuration = Duration.zero;
    controller
      ..duration = Duration.zero
      ..reverseDuration = Duration.zero;
    switch (controller.status) {
      case AnimationStatus.forward:
        controller.value = 1;
      case AnimationStatus.reverse:
        controller.value = 0;
      case AnimationStatus.completed || AnimationStatus.dismissed:
        break;
    }
  }

  late final CurvedAnimation _opacity = CurvedAnimation(
    parent: animation!,
    curve: const Interval(0, _fadeInShare),
    reverseCurve: Easing.linear,
  );

  late final CurvedAnimation _growth = CurvedAnimation(
    parent: animation!,
    curve: Motion.inPlace,
    reverseCurve: Easing.linear,
  );

  late final MenuMotion _motion = MenuMotion(
    opacity: _opacity,
    scale: _growth.drive(Tween<double>(begin: menuHiddenScale, end: 1)),
  );

  static MenuMotion _motionOf(BuildContext context) =>
      (ModalRoute.of(context)! as _AnchoredMenuRoute)._motion;

  @override
  void dispose() {
    _opacity.dispose();
    _growth.dispose();
    super.dispose();
  }
}

/// Settles the menu's route once reduced motion is turned on.
class _SettlesUnderReducedMotion extends StatefulWidget {
  const _SettlesUnderReducedMotion({required this.child});

  final Widget child;

  @override
  State<_SettlesUnderReducedMotion> createState() =>
      _SettlesUnderReducedMotionState();
}

class _SettlesUnderReducedMotionState
    extends State<_SettlesUnderReducedMotion> {
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!Motion.of(context).isReduced) return;
    final route = ModalRoute.of(context)! as _AnchoredMenuRoute;
    // Ending the way out removes the route, which the navigator must not do
    // while this build is under way.
    WidgetsBinding.instance.addPostFrameCallback((_) => route._settle());
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
