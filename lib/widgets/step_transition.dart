import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Moves from one step of a flow to the next, such as from waiting for the
/// other device to comparing emoji: the step that ends fades out, then the
/// next one fades in, while the height goes over to the next step's instead
/// of jumping to it. Under reduced motion the next step shows at once.
///
/// A different [step] means a different [child], which starts afresh; the
/// same [step] updates the child in place. The step that ends stays on
/// screen while it fades, but out of reach of pointers, the keyboard and
/// assistive technology, and the next one comes within their reach once it
/// starts to show, so a press or key meant for the step that ends cannot
/// land on an action of the next one it never saw.
///
/// It holds an animation only while the steps change.
class StepTransition extends StatefulWidget {
  const StepTransition({super.key, required this.step, required this.child});

  /// The step [child] shows, compared with `==`.
  final Object step;
  final Widget child;

  /// How long a change of steps takes, the change of height included.
  static Duration durationOf(Motion motion) => motion.medium1;

  /// The share of the change the step that ends takes to fade out: a
  /// [Motion.short2] of the [Motion.medium1], leaving a [Motion.short3] for
  /// the next step to fade in.
  static const double fadeOutShare = 0.4;

  /// How long the next step stays out of sight while the step that ends
  /// fades out, which what moves in it should wait out.
  static Duration fadeOutOf(Motion motion) => motion.short2;

  /// Whether [context] is in a step that has just come in through a change
  /// of steps, rather than one that was there from the start.
  static bool isArriving(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_ArrivingStep>()?.isArriving ??
      false;

  @override
  State<StepTransition> createState() => _StepTransitionState();
}

class _StepTransitionState extends State<StepTransition>
    with TickerProviderStateMixin {
  AnimationController? _controller;
  final List<CurvedAnimation> _curves = [];
  Animation<double>? _fadeOut;
  Animation<double>? _fadeIn;
  Animation<double>? _height;

  /// The step that ends and what it showed, while it fades out.
  Object? _leavingStep;
  Widget? _leavingChild;

  /// Counts the changes, so the height knows when to start from where it is.
  int _change = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced && _controller != null) {
      _settle();
    }
  }

  @override
  void didUpdateWidget(StepTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.step == widget.step) {
      return;
    }
    final duration = StepTransition.durationOf(Motion.of(context));
    if (duration == Duration.zero) {
      _settle();
      return;
    }
    // A step that ends before it fully came in leaves from where it got to;
    // one still on its way out is dropped.
    final shownOpacity = _fadeIn?.value ?? 1;
    _leavingStep = oldWidget.step;
    _leavingChild = oldWidget.child;
    _change++;
    _release();
    final controller = AnimationController(vsync: this, duration: duration)
      ..addStatusListener(_onStatusChanged);
    _controller = controller;
    CurvedAnimation curve(Curve curve) {
      final curved = CurvedAnimation(parent: controller, curve: curve);
      _curves.add(curved);
      return curved;
    }

    _fadeOut = ReverseAnimation(
      curve(const Interval(0, StepTransition.fadeOutShare, curve: Motion.exit)),
    ).drive(Tween(begin: 0, end: shownOpacity));
    _fadeIn = curve(
      const Interval(StepTransition.fadeOutShare, 1, curve: Motion.enter),
    );
    _height = curve(Motion.inPlace);
    controller.forward();
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isCompleted) {
      setState(_settle);
    }
  }

  void _settle() {
    _leavingStep = null;
    _leavingChild = null;
    _release();
  }

  void _release() {
    for (final curve in _curves) {
      curve.dispose();
    }
    _curves.clear();
    _controller?.dispose();
    _controller = null;
    _fadeOut = null;
    _fadeIn = null;
    _height = null;
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final leavingChild = _leavingChild;
    final fadeIn = _fadeIn;
    return _StepHeight(
      change: _change,
      progress: _height,
      child: Stack(
        fit: StackFit.passthrough,
        clipBehavior: Clip.none,
        children: [
          // Both roles take the same widgets, so that the step that ends
          // keeps its state while it fades, and the next one once it is in.
          Positioned(
            key: ValueKey<Object>(widget.step),
            child: _ArrivingStep(
              isArriving: fadeIn != null,
              child: _StepLayer(
                opacity: fadeIn ?? kAlwaysCompleteAnimation,
                isLeaving: false,
                child: widget.child,
              ),
            ),
          ),
          if (leavingChild != null)
            Positioned(
              key: ValueKey<Object>(_leavingStep!),
              top: 0,
              left: 0,
              right: 0,
              child: _ArrivingStep(
                isArriving: false,
                child: _StepLayer(
                  opacity: _fadeOut!,
                  isLeaving: true,
                  child: leavingChild,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ArrivingStep extends InheritedWidget {
  const _ArrivingStep({required this.isArriving, required super.child});

  final bool isArriving;

  @override
  bool updateShouldNotify(_ArrivingStep oldWidget) => false;
}

class _StepLayer extends StatelessWidget {
  const _StepLayer({
    required this.opacity,
    required this.isLeaving,
    required this.child,
  });

  final Animation<double> opacity;
  final bool isLeaving;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: opacity,
      child: _ReachableOnceShown(
        opacity: isLeaving ? null : opacity,
        excluding: isLeaving,
        child: _ShownHitTest(
          opacity: isLeaving ? null : opacity,
          child: IgnorePointer(ignoring: isLeaving, child: child),
        ),
      ),
    );
  }
}

/// Out of reach of the keyboard and assistive technology while [excluding],
/// and also while [opacity] is still at zero, rebuilding only when that
/// changes rather than on every frame.
class _ReachableOnceShown extends StatefulWidget {
  const _ReachableOnceShown({
    required this.opacity,
    required this.excluding,
    required this.child,
  });

  final Animation<double>? opacity;
  final bool excluding;
  final Widget child;

  @override
  State<_ReachableOnceShown> createState() => _ReachableOnceShownState();
}

class _ReachableOnceShownState extends State<_ReachableOnceShown> {
  late bool _isHidden = _hiddenNow;

  bool get _hiddenNow => (widget.opacity?.value ?? 1) == 0;

  @override
  void initState() {
    super.initState();
    widget.opacity?.addListener(_onOpacity);
  }

  @override
  void didUpdateWidget(_ReachableOnceShown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.opacity, widget.opacity)) {
      oldWidget.opacity?.removeListener(_onOpacity);
      widget.opacity?.addListener(_onOpacity);
      _isHidden = _hiddenNow;
    }
  }

  void _onOpacity() {
    if (_hiddenNow != _isHidden) {
      setState(() => _isHidden = _hiddenNow);
    }
  }

  @override
  void dispose() {
    widget.opacity?.removeListener(_onOpacity);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final excluding = widget.excluding || _isHidden;
    return ExcludeFocus(
      excluding: excluding,
      child: ExcludeSemantics(excluding: excluding, child: widget.child),
    );
  }
}

/// Takes pointers only once [opacity] is above zero.
class _ShownHitTest extends SingleChildRenderObjectWidget {
  const _ShownHitTest({required this.opacity, required super.child});

  final Animation<double>? opacity;

  @override
  _RenderShownHitTest createRenderObject(BuildContext context) =>
      _RenderShownHitTest(opacity);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderShownHitTest renderObject,
  ) {
    renderObject.opacity = opacity;
  }
}

class _RenderShownHitTest extends RenderProxyBox {
  _RenderShownHitTest(this.opacity);

  Animation<double>? opacity;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if ((opacity?.value ?? 1) == 0) {
      return false;
    }
    return super.hitTest(result, position: position);
  }
}

/// As tall as its child, except while [progress] runs: it then goes from the
/// height it had when [change] last changed to its child's, clipping what
/// does not fit.
class _StepHeight extends SingleChildRenderObjectWidget {
  const _StepHeight({
    required this.change,
    required this.progress,
    required super.child,
  });

  final int change;
  final Animation<double>? progress;

  @override
  _RenderStepHeight createRenderObject(BuildContext context) =>
      _RenderStepHeight(change: change, progress: progress);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderStepHeight renderObject,
  ) {
    renderObject.update(change: change, progress: progress);
  }
}

class _RenderStepHeight extends RenderProxyBox {
  _RenderStepHeight({required this._change, required this._progress});

  int _change;
  Animation<double>? _progress;
  double? _from;
  final LayerHandle<ClipRectLayer> _clipLayer = LayerHandle<ClipRectLayer>();

  void update({required int change, required Animation<double>? progress}) {
    if (change != _change) {
      _change = change;
      _from = hasSize ? size.height : null;
    }
    if (identical(progress, _progress)) {
      return;
    }
    if (attached) {
      _progress?.removeListener(markNeedsLayout);
      progress?.addListener(markNeedsLayout);
    }
    _progress = progress;
    if (progress == null) {
      _from = null;
    }
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress?.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    _progress?.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void dispose() {
    _clipLayer.layer = null;
    super.dispose();
  }

  double _heightFor(double childHeight) {
    final from = _from;
    final progress = _progress;
    if (from == null || progress == null) {
      return childHeight;
    }
    return from + (childHeight - from) * progress.value;
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final child = this.child;
    if (child == null) {
      return constraints.smallest;
    }
    final childSize = child.getDryLayout(constraints.copyWith(minHeight: 0));
    return constraints.constrain(
      Size(childSize.width, _heightFor(childSize.height)),
    );
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints.copyWith(minHeight: 0), parentUsesSize: true);
    size = constraints.constrain(
      Size(child.size.width, _heightFor(child.size.height)),
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) {
      return;
    }
    if (_progress == null) {
      _clipLayer.layer = null;
      super.paint(context, offset);
      return;
    }
    // The step that ends may reach beyond the height, and so may the next.
    _clipLayer.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      super.paint,
      oldLayer: _clipLayer.layer,
    );
  }
}
