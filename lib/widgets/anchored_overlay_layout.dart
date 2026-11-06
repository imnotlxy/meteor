import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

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

  const AnchoredOverlayDelegate({this.anchor, this.repaint});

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
    if (value.runtimeType != old.runtimeType || value.shouldRelayout(old)) {
      markNeedsLayout();
    } else if (value.shouldRepaint(old)) {
      markNeedsPaint();
    }
  }

  int? _repaintCallbackId;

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
  }

  @override
  void detach() {
    _delegate.repaint?.removeListener(markNeedsPaint);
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
    defaultPaint(context, offset);
  }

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
    return defaultHitTestChildren(result, position: position);
  }
}
