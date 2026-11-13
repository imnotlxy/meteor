import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Fades from one child over to the next when [child] is a different widget,
/// one that [Widget.canUpdate] would not update in place, as
/// [AnimatedSwitcher] does; the new child grows from [hiddenScale] while the
/// old one shrinks to it. It holds an animation only while children change:
/// one that rests has no controller and no ticker, and under reduced motion
/// the next child takes the place of the last at once.
///
/// The child keeps its element through all of this, so a text field in it
/// keeps its focus and what is being composed in it, and one that comes back
/// while it leaves turns around where it is. What leaves is out of
/// reach of pointers, the keyboard and assistive technology, while a pointer
/// that pressed it before it began to leave is still followed to its end.
class MotionSwitcher extends StatefulWidget {
  const MotionSwitcher({
    super.key,
    required this.duration,
    this.enterCurve = Motion.inPlace,
    this.exitCurve = Motion.inPlace,
    this.hiddenScale = 1,
    this.alignment = Alignment.center,
    required this.child,
  });

  /// A step of [Motion], so it is zero under reduced motion.
  final Duration duration;
  final Curve enterCurve;
  final Curve exitCurve;

  /// How large a child is, relative to its size, before it comes and after
  /// it went.
  final double hiddenScale;

  /// Where children are put relative to one another while they change.
  final AlignmentGeometry alignment;

  final Widget child;

  @override
  State<MotionSwitcher> createState() => _MotionSwitcherState();
}

/// A child on screen and, while it comes or goes, how far it has come.
class _Entry {
  _Entry(this.widget);

  Widget widget;
  AnimationController? controller;
  CurvedAnimation? shown;

  void release() {
    shown?.dispose();
    controller?.dispose();
    shown = null;
    controller = null;
  }
}

class _MotionSwitcherState extends State<MotionSwitcher>
    with TickerProviderStateMixin {
  late _Entry _current;
  final List<_Entry> _leaving = [];

  @override
  void initState() {
    super.initState();
    _current = _Entry(widget.child);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      _settle();
    }
  }

  @override
  void didUpdateWidget(MotionSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    for (final entry in [..._leaving, _current]) {
      entry.shown
        ?..curve = widget.enterCurve
        ..reverseCurve = widget.exitCurve.flipped;
    }
    if (Widget.canUpdate(_current.widget, widget.child)) {
      _current.widget = widget.child;
      return;
    }
    final previous = _current;
    // A child that comes back while it leaves turns around where it is, and
    // is the one it was.
    final returning = _leaving
        .where((entry) => Widget.canUpdate(entry.widget, widget.child))
        .firstOrNull;
    if (returning != null) {
      _leaving.remove(returning);
      returning.widget = widget.child;
    }
    _current = returning ?? _Entry(widget.child);
    if (widget.duration == Duration.zero) {
      previous.release();
      _settle();
      return;
    }
    _leaving.add(previous);
    _animate(previous).animateBack(0, duration: widget.duration);
    final controller = _animate(_current, from: 0);
    controller.animateTo(1, duration: widget.duration);
  }

  AnimationController _animate(_Entry entry, {double from = 1}) {
    if (entry.controller case final controller?) {
      return controller;
    }
    final controller = AnimationController(
      debugLabel: 'MotionSwitcher',
      vsync: this,
      value: from,
    )..addStatusListener((status) => _onStatusChanged(entry, status));
    entry
      ..controller = controller
      ..shown = CurvedAnimation(
        parent: controller,
        curve: widget.enterCurve,
        reverseCurve: widget.exitCurve.flipped,
      );
    return controller;
  }

  void _onStatusChanged(_Entry entry, AnimationStatus status) {
    if (status.isAnimating) {
      return;
    }
    setState(() {
      entry.release();
      _leaving.remove(entry);
    });
  }

  /// Ends every change at once, for when there is no time for it.
  void _settle() {
    for (final entry in _leaving) {
      entry.release();
    }
    _leaving.clear();
    _current.release();
  }

  @override
  void dispose() {
    _settle();
    super.dispose();
  }

  Widget _build(_Entry entry, {required bool isLeaving}) {
    final shown = entry.shown ?? kAlwaysCompleteAnimation;
    return KeyedSubtree(
      key: ObjectKey(entry),
      child: FadeTransition(
        opacity: shown,
        child: ScaleTransition(
          scale: entry.shown == null || widget.hiddenScale == 1
              ? kAlwaysCompleteAnimation
              : shown.drive(Tween<double>(begin: widget.hiddenScale, end: 1)),
          child: ExcludeFocus(
            excluding: isLeaving,
            child: ExcludeSemantics(
              excluding: isLeaving,
              child: IgnorePointer(ignoring: isLeaving, child: entry.widget),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      alignment: widget.alignment,
      children: [
        for (final entry in _leaving) _build(entry, isLeaving: true),
        _build(_current, isLeaving: false),
      ],
    );
  }
}
