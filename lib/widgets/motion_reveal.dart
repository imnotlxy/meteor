import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// How fast a [MotionReveal] opens and closes, and along which curves.
enum RevealPace {
  /// For banners and bars, which take a part of the page for themselves.
  banner(enterCurve: Motion.inPlace, exitCurve: Motion.inPlace),

  /// For a strip that belongs to a control, like what the composer replies
  /// to.
  strip(enterCurve: Motion.enter, exitCurve: Motion.exit),

  /// For a line of text within a form, like what went wrong with the last
  /// try.
  notice(enterCurve: Motion.inPlace, exitCurve: Motion.inPlace),

  /// For what opens inside a message, like the body of a `<details>`.
  inline(enterCurve: Motion.inPlace, exitCurve: Motion.inPlace);

  const RevealPace({required this.enterCurve, required this.exitCurve});

  final Curve enterCurve;
  final Curve exitCurve;

  Duration _enter(Motion motion) => switch (this) {
    banner => motion.medium1,
    strip || notice || inline => motion.short4,
  };

  Duration _exit(Motion motion) => switch (this) {
    banner => motion.short4,
    strip || notice || inline => motion.short3,
  };
}

/// Makes room for [child] and fades it in when it appears, and closes over
/// it while it fades out once [child] is null, instead of pushing what is
/// next to it away at once. A child that is there from the start is simply
/// shown, and under reduced motion every change happens at once. It holds an
/// animation only while it opens or closes.
///
/// It takes the width its child takes; [alignment] says which edge of the
/// child stays where it is while the height changes.
class MotionReveal extends StatefulWidget {
  const MotionReveal({
    super.key,
    this.pace = RevealPace.banner,
    this.alignment = Alignment.topCenter,
    this.onClosed,
    this.onResize,
    required this.child,
  });

  final RevealPace pace;
  final Alignment alignment;

  /// Called once each time what left has closed over in its own time, after
  /// its last frame. Nothing is called for a close that does not run its
  /// course, which whoever caused it already knows of: what comes back
  /// before it closed, what goes at once under reduced motion, also when
  /// motion is reduced while it closes, and a reveal that goes away itself.
  final VoidCallback? onClosed;

  /// Called on every frame its height changes, before that frame is laid
  /// out, for whoever has to keep something in place around it.
  final VoidCallback? onResize;

  final Widget? child;

  @override
  State<MotionReveal> createState() => _MotionRevealState();
}

class _MotionRevealState extends State<MotionReveal>
    with TickerProviderStateMixin {
  /// Only there while it opens or closes, so that one at rest, like the
  /// body of a `<details>` in each of many messages, holds no controller and
  /// no ticker.
  AnimationController? _controller;
  CurvedAnimation? _extent;

  /// The child on screen, which stays while it leaves.
  Widget? _shown;

  bool get _isLeaving => widget.child == null && _shown != null;

  @override
  void initState() {
    super.initState();
    _shown = widget.child;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced && _controller != null) {
      _settle();
    }
  }

  @override
  void didUpdateWidget(MotionReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    _extent
      ?..curve = widget.pace.enterCurve
      ..reverseCurve = widget.pace.exitCurve.flipped;
    final child = widget.child;
    if (child != null) {
      _shown = child;
      if (oldWidget.child == null) {
        _animateTo(1, widget.pace._enter(Motion.of(context)));
      }
    } else if (oldWidget.child != null) {
      _animateTo(0, widget.pace._exit(Motion.of(context)));
    }
  }

  void _animateTo(double target, Duration duration) {
    if (duration == Duration.zero) {
      _settle();
      return;
    }
    // Turning around halfway takes the rest of the way, not a new start.
    final controller = _controller ?? _startFrom(1 - target);
    if (target == 1) {
      controller.animateTo(1, duration: duration);
    } else {
      controller.animateBack(0, duration: duration);
    }
  }

  AnimationController _startFrom(double value) {
    final controller =
        AnimationController(
            debugLabel: 'MotionReveal',
            vsync: this,
            value: value,
          )
          ..addListener(_onTick)
          ..addStatusListener(_onStatusChanged);
    _extent = CurvedAnimation(
      parent: controller,
      curve: widget.pace.enterCurve,
      reverseCurve: widget.pace.exitCurve.flipped,
    );
    return _controller = controller;
  }

  /// Puts the child where it is going, for when there is no time to get
  /// there.
  void _settle() {
    if (widget.child == null) {
      _shown = null;
    }
    _release();
  }

  void _onTick() => widget.onResize?.call();

  void _onStatusChanged(AnimationStatus status) {
    if (status.isAnimating) {
      return;
    }
    final closed = _isLeaving;
    setState(_settle);
    if (closed) {
      widget.onClosed?.call();
    }
  }

  void _release() {
    _extent?.dispose();
    _controller?.dispose();
    _extent = null;
    _controller = null;
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    if (shown == null) {
      return const SizedBox.shrink();
    }
    final extent = _extent ?? kAlwaysCompleteAnimation;
    final isLeaving = _isLeaving;
    return _RevealExtent(
      extent: extent,
      alignment: widget.alignment,
      child: FadeTransition(
        opacity: extent,
        // What leaves is gone for everyone but the eye: its callbacks belong
        // to a state that is no more, so neither a pointer nor the keyboard
        // nor a screen reader reaches it, and the focus it held is given up.
        child: ExcludeFocus(
          excluding: isLeaving,
          child: ExcludeSemantics(
            excluding: isLeaving,
            child: IgnorePointer(ignoring: isLeaving, child: shown),
          ),
        ),
      ),
    );
  }
}

/// Closes over [child] while it fades out once [isShown] turns false, and
/// opens to make room for it again while it fades in, over the same
/// [duration] both ways. Unlike [MotionReveal], the child stays mounted while
/// it is hidden, keeping its state, as a [Visibility] with `maintainState`
/// would: hidden, it takes no room, has no focus and no running tickers.
///
/// It is shown or hidden as it is at first, and under reduced motion every
/// change happens at once.
class MotionCollapse extends StatefulWidget {
  const MotionCollapse({
    super.key,
    required this.isShown,
    required this.duration,
    this.alignment = Alignment.bottomCenter,
    required this.child,
  });

  final bool isShown;

  /// A step of [Motion], so it is zero under reduced motion.
  final Duration duration;

  final Alignment alignment;
  final Widget child;

  @override
  State<MotionCollapse> createState() => _MotionCollapseState();
}

class _MotionCollapseState extends State<MotionCollapse>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    value: widget.isShown ? 1 : 0,
  )..addStatusListener(_onStatusChanged);
  late final CurvedAnimation _extent = CurvedAnimation(
    parent: _controller,
    curve: Motion.inPlace,
  );

  /// Whether the child is hidden all the way, rather than only on its way
  /// out.
  late bool _isHidden = !widget.isShown;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced && _controller.isAnimating) {
      _settle();
    }
  }

  @override
  void didUpdateWidget(MotionCollapse oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isShown == widget.isShown) {
      return;
    }
    if (widget.duration == Duration.zero) {
      _settle();
    } else if (widget.isShown) {
      _isHidden = false;
      _controller.animateTo(1, duration: widget.duration);
    } else {
      _controller.animateBack(0, duration: widget.duration);
    }
  }

  void _settle() {
    _controller.value = widget.isShown ? 1 : 0;
    _isHidden = !widget.isShown;
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isDismissed && !widget.isShown && !_isHidden) {
      setState(() => _isHidden = true);
    }
  }

  @override
  void dispose() {
    _extent.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLeaving = !widget.isShown;
    return _RevealExtent(
      extent: _extent,
      alignment: widget.alignment,
      child: FadeTransition(
        opacity: _extent,
        child: Visibility(
          visible: !_isHidden,
          maintainState: true,
          // On its way out it is as gone as once hidden for all but the eye.
          child: ExcludeFocus(
            excluding: isLeaving,
            child: ExcludeSemantics(
              excluding: isLeaving,
              child: IgnorePointer(ignoring: isLeaving, child: widget.child),
            ),
          ),
        ),
      ),
    );
  }
}

class _RevealExtent extends SingleChildRenderObjectWidget {
  const _RevealExtent({
    required this.extent,
    required this.alignment,
    required super.child,
  });

  final Animation<double> extent;
  final Alignment alignment;

  @override
  _RenderRevealExtent createRenderObject(BuildContext context) =>
      _RenderRevealExtent(extent: extent, alignment: alignment);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderRevealExtent renderObject,
  ) {
    renderObject
      ..extent = extent
      ..alignment = alignment;
  }
}

/// As wide as its child and [extent] of its height, clipping the rest. The
/// child is laid out as if it were alone, so it does not reflow while the
/// height changes.
class _RenderRevealExtent extends RenderShiftedBox {
  _RenderRevealExtent({required this._extent, required this._alignment})
    : super(null);

  Animation<double> _extent;
  Alignment _alignment;
  final LayerHandle<ClipRectLayer> _clipLayer = LayerHandle<ClipRectLayer>();

  set extent(Animation<double> value) {
    if (identical(value, _extent)) {
      return;
    }
    if (attached) {
      _extent.removeListener(markNeedsLayout);
      value.addListener(markNeedsLayout);
    }
    _extent = value;
    markNeedsLayout();
  }

  set alignment(Alignment value) {
    if (value == _alignment) {
      return;
    }
    _alignment = value;
    markNeedsLayout();
  }

  double get _fraction => _extent.value.clamp(0.0, 1.0);

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _extent.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    _extent.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void dispose() {
    _clipLayer.layer = null;
    super.dispose();
  }

  @override
  double computeMinIntrinsicHeight(double width) =>
      super.computeMinIntrinsicHeight(width) * _fraction;

  @override
  double computeMaxIntrinsicHeight(double width) =>
      super.computeMaxIntrinsicHeight(width) * _fraction;

  BoxConstraints _childConstraints(BoxConstraints constraints) =>
      constraints.copyWith(minHeight: 0);

  Size _sizeFor(BoxConstraints constraints, Size childSize) => constraints
      .constrain(Size(childSize.width, childSize.height * _fraction));

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final child = this.child;
    if (child == null) {
      return constraints.smallest;
    }
    return _sizeFor(
      constraints,
      child.getDryLayout(_childConstraints(constraints)),
    );
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(_childConstraints(constraints), parentUsesSize: true);
    size = _sizeFor(constraints, child.size);
    (child.parentData! as BoxParentData).offset = Offset(
      0,
      (size.height - child.size.height) * (_alignment.y + 1) / 2,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null || size.isEmpty) {
      _clipLayer.layer = null;
      return;
    }
    if (size.height >= child.size.height) {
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
