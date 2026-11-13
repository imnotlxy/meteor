import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Follows the size of [child] over [duration] instead of taking it at once,
/// like [AnimatedSize], but holds an animation only while the size changes:
/// one that rests has no controller and no ticker. A change that comes while
/// it is still on its way goes on from the size it has reached.
///
/// Under reduced motion it takes [child]'s size at once. [AnimatedSize]
/// cannot do that with a zero duration: its animation would end during its
/// own layout and ask for that layout again.
class MotionAnimatedSize extends StatefulWidget {
  const MotionAnimatedSize({
    super.key,
    required this.duration,
    this.alignment = Alignment.center,
    required this.child,
  });

  /// A step of [Motion], so it is zero under reduced motion.
  final Duration duration;
  final AlignmentGeometry alignment;
  final Widget child;

  @override
  State<MotionAnimatedSize> createState() => _MotionAnimatedSizeState();
}

class _MotionAnimatedSizeState extends State<MotionAnimatedSize>
    with TickerProviderStateMixin {
  @override
  Widget build(BuildContext context) {
    if (widget.duration == Duration.zero) {
      return widget.child;
    }
    return _AnimatedSizeBox(
      vsync: this,
      duration: widget.duration,
      alignment: widget.alignment,
      child: widget.child,
    );
  }
}

class _AnimatedSizeBox extends SingleChildRenderObjectWidget {
  const _AnimatedSizeBox({
    required this.vsync,
    required this.duration,
    required this.alignment,
    required super.child,
  });

  final TickerProvider vsync;
  final Duration duration;
  final AlignmentGeometry alignment;

  @override
  _RenderAnimatedSizeBox createRenderObject(BuildContext context) =>
      _RenderAnimatedSizeBox(
        vsync: vsync,
        duration: duration,
        alignment: alignment,
        textDirection: Directionality.maybeOf(context),
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderAnimatedSizeBox renderObject,
  ) {
    renderObject
      ..vsync = vsync
      ..duration = duration
      ..alignment = alignment
      ..textDirection = Directionality.maybeOf(context);
  }
}

class _RenderAnimatedSizeBox extends RenderAligningShiftedBox {
  _RenderAnimatedSizeBox({
    required this.vsync,
    required this.duration,
    required super.alignment,
    required super.textDirection,
  });

  TickerProvider vsync;
  Duration duration;

  /// Made when the child's size changes and let go of once its size is
  /// reached.
  AnimationController? _controller;

  /// The size it had when the latest change began.
  Size _from = Size.zero;

  /// The child's size, once it was laid out.
  Size? _to;

  final LayerHandle<ClipRectLayer> _clipLayer = LayerHandle<ClipRectLayer>();
  bool _clips = false;

  Size get _current => switch ((_controller, _to)) {
    (final controller?, final to?) => Size.lerp(
      _from,
      to,
      Motion.inPlace.transform(controller.value),
    )!,
    (_, final to?) => to,
    (_, null) => Size.zero,
  };

  void _resize(Size from, Size to) {
    _from = from;
    _to = to;
    final controller = _controller ?? _start();
    _laidOutAt = 0;
    controller.duration = duration;
    controller.forward(from: 0);
  }

  AnimationController _start() {
    final controller =
        AnimationController(debugLabel: 'MotionAnimatedSize', vsync: vsync)
          ..addListener(_onTick)
          ..addStatusListener(_onStatusChanged);
    return _controller = controller;
  }

  /// Where the animation was at the latest layout, so that starting it from
  /// within a layout does not ask for another.
  double? _laidOutAt;

  void _onTick() {
    if (_controller?.value != _laidOutAt) {
      markNeedsLayout();
    }
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isCompleted) {
      _release();
      markNeedsLayout();
    }
  }

  void _release() {
    _controller?.dispose();
    _controller = null;
  }

  @override
  void detach() {
    // Back on screen, it has its child's size from the start.
    _release();
    super.detach();
  }

  @override
  void dispose() {
    _release();
    _clipLayer.layer = null;
    super.dispose();
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final child = this.child;
    if (child == null || constraints.isTight) {
      return constraints.smallest;
    }
    final childSize = child.getDryLayout(constraints);
    return constraints.constrain(_controller == null ? childSize : _current);
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null || constraints.isTight) {
      _release();
      _to = null;
      child?.layout(constraints);
      size = constraints.smallest;
      _clips = false;
      return;
    }
    child.layout(constraints, parentUsesSize: true);
    final target = child.size;
    final previous = _to;
    if (previous == null) {
      _to = target;
    } else if (target != previous) {
      _resize(hasSize ? size : previous, target);
    }
    size = constraints.constrain(_current);
    _laidOutAt = _controller?.value;
    alignChild();
    _clips = size.width < target.width || size.height < target.height;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null || !_clips) {
      _clipLayer.layer = null;
      super.paint(context, offset);
      return;
    }
    _clipLayer.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      super.paint,
      oldLayer: _clipLayer.layer,
    );
  }
}
