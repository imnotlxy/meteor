import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Lets a small element such as a badge or a floating button grow and fade
/// in when it appears, and shrink and fade out once [child] is null, instead
/// of popping in and out. A child that is there from the start is simply
/// shown unless it [appears], a new child in place of one that shows takes
/// its place at once, and under reduced motion every change happens at once.
///
/// While it leaves, the last child stays on screen but out of reach of
/// pointers, the keyboard and assistive technology, and takes its place in
/// the layout until it is gone.
class MotionPresence extends StatefulWidget {
  const MotionPresence({
    super.key,
    required this.enter,
    required this.exit,
    this.enterCurve = Motion.enter,
    this.exitCurve = Motion.exit,
    this.hiddenScale = 0,
    this.hiddenOffset = Offset.zero,
    this.transitionBuilder,
    this.appears = false,
    required this.child,
  });

  /// How long appearing takes; a step of [Motion], so it is zero under
  /// reduced motion.
  final Duration enter;

  /// How long leaving takes; a step of [Motion] too.
  final Duration exit;

  final Curve enterCurve;
  final Curve exitCurve;

  /// How large the child is, relative to its size, while it is not there.
  final double hiddenScale;

  /// How far, in logical pixels, the child is from its place while it is not
  /// there.
  final Offset hiddenOffset;

  /// Shows [child] as far as [shown] has come, from 0 for not there to 1,
  /// for a child that moves its parts in ways of their own. It is told
  /// [kAlwaysCompleteAnimation] at rest, and replaces [hiddenScale] and
  /// [hiddenOffset] rather than adding to them. Without it, the child grows
  /// from [hiddenScale] and moves in from [hiddenOffset] while it fades in.
  final Widget Function(Animation<double> shown, Widget child)?
  transitionBuilder;

  /// Whether a child there from the start comes in like one that appears
  /// later, for a presence made for something new rather than for something
  /// that was already there. Only read when it is first built.
  final bool appears;

  final Widget? child;

  @override
  State<MotionPresence> createState() => _MotionPresenceState();
}

class _MotionPresenceState extends State<MotionPresence>
    with TickerProviderStateMixin {
  /// Only there while it moves: lists show badges by the hundred, and one
  /// that rests needs no controller and no ticker.
  AnimationController? _controller;
  CurvedAnimation? _shown;

  /// The child on screen, which stays while it leaves.
  Widget? _child;

  bool get _isLeaving => widget.child == null && _child != null;

  @override
  void initState() {
    super.initState();
    _child = widget.child;
    if (widget.appears && _child != null) {
      _animateTo(1, widget.enter);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced && _controller != null) {
      _settle();
    }
  }

  @override
  void didUpdateWidget(MotionPresence oldWidget) {
    super.didUpdateWidget(oldWidget);
    _shown
      ?..curve = widget.enterCurve
      ..reverseCurve = widget.exitCurve.flipped;
    final child = widget.child;
    if (child != null) {
      _child = child;
      if (oldWidget.child == null) {
        _animateTo(1, widget.enter);
      }
    } else if (oldWidget.child != null) {
      _animateTo(0, widget.exit);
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
    final controller = AnimationController(
      debugLabel: 'MotionPresence',
      vsync: this,
      value: value,
    )..addStatusListener(_onStatusChanged);
    _shown = CurvedAnimation(
      parent: controller,
      curve: widget.enterCurve,
      reverseCurve: widget.exitCurve.flipped,
    );
    return _controller = controller;
  }

  /// Puts the child where it is going, for when there is no time to get
  /// there.
  void _settle() {
    if (widget.child == null) {
      _child = null;
    }
    _release();
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isAnimating) {
      return;
    }
    setState(_settle);
  }

  void _release() {
    _shown?.dispose();
    _controller?.dispose();
    _shown = null;
    _controller = null;
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final child = _child;
    if (child == null) {
      return const SizedBox.shrink();
    }
    final shown = _shown ?? kAlwaysCompleteAnimation;
    final isLeaving = _isLeaving;
    final reachable = ExcludeFocus(
      excluding: isLeaving,
      child: ExcludeSemantics(
        excluding: isLeaving,
        child: IgnorePointer(ignoring: isLeaving, child: child),
      ),
    );
    final transitionBuilder = widget.transitionBuilder;
    if (transitionBuilder != null) {
      return transitionBuilder(shown, reachable);
    }
    return _ShiftTransition(
      shown: shown,
      hiddenOffset: widget.hiddenOffset,
      child: ScaleTransition(
        scale: _shown == null
            ? kAlwaysCompleteAnimation
            : shown.drive(Tween<double>(begin: widget.hiddenScale, end: 1)),
        child: FadeTransition(opacity: shown, child: reachable),
      ),
    );
  }
}

/// Moves its child by [hiddenOffset] times what is left of [shown], in paint
/// only.
class _ShiftTransition extends AnimatedWidget {
  const _ShiftTransition({
    required Animation<double> shown,
    required this.hiddenOffset,
    required this.child,
  }) : super(listenable: shown);

  final Offset hiddenOffset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final hidden = 1 - (listenable as Animation<double>).value;
    return Transform.translate(offset: hiddenOffset * hidden, child: child);
  }
}
