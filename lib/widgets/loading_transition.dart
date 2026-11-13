import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// A centered spinner that only fades in once the wait has lasted long enough
/// to be worth showing, so a quick load does not flash one.
class DelayedProgressIndicator extends StatefulWidget {
  const DelayedProgressIndicator({this.semanticsLabel, super.key})
    : _isLinear = false;

  /// A thin bar instead, across the top of content that stays while it
  /// loads again; see [ReloadingContent].
  const DelayedProgressIndicator.linear({this.semanticsLabel, super.key})
    : _isLinear = true;

  /// Not an animation, so it also holds under reduced motion.
  static const Duration delay = Durations.medium2;

  final String? semanticsLabel;
  final bool _isLinear;

  @override
  State<DelayedProgressIndicator> createState() =>
      _DelayedProgressIndicatorState();
}

class _DelayedProgressIndicatorState extends State<DelayedProgressIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(vsync: this);
  late final Timer _delay;
  bool _isDue = false;

  @override
  void initState() {
    super.initState();
    _delay = Timer(DelayedProgressIndicator.delay, () {
      setState(() => _isDue = true);
      _fade.forward();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _followMotion(_fade, Motion.of(context));
  }

  @override
  void dispose() {
    _delay.cancel();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final indicator = FadeTransition(
      opacity: _fade,
      // The indicator keeps its place from the start, but must not ask for
      // frames while nothing of it shows.
      child: TickerMode(
        enabled: _isDue,
        child: widget._isLinear
            ? LinearProgressIndicator(
                minHeight: 2,
                semanticsLabel: widget.semanticsLabel,
              )
            : CircularProgressIndicator(semanticsLabel: widget.semanticsLabel),
      ),
    );
    return widget._isLinear ? indicator : Center(child: indicator);
  }
}

/// What the last load showed, such as the results of a search, kept in place
/// while the next load runs, with a thin bar across its top once the wait is
/// worth showing. Emptying the page and filling it again would make it flash
/// each time, for example with every word typed into a search.
///
/// [child] must be what the last load showed, as it was: shown under the
/// next one's question, it must not look like its answer.
class ReloadingContent extends StatelessWidget {
  const ReloadingContent({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.passthrough,
      children: [
        child,
        const PositionedDirectional(
          top: 0,
          start: 0,
          end: 0,
          child: DelayedProgressIndicator.linear(),
        ),
      ],
    );
  }
}

/// Fades [child] in when a load ends, without moving it. Content that is
/// there from the start shows at once.
///
/// The load is on while [child] is the [DelayedProgressIndicator] standing in
/// for the content, so a build method only has to return one or the other.
/// Content that stays in the tree while it loads says so with [isLoading].
class LoadingTransition extends StatefulWidget {
  const LoadingTransition({required this.child, bool? isLoading, super.key})
    : isLoading = isLoading ?? child is DelayedProgressIndicator;

  final bool isLoading;
  final Widget child;

  @override
  State<LoadingTransition> createState() => _LoadingTransitionState();
}

class _LoadingTransitionState extends State<LoadingTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(
    vsync: this,
    value: 1,
  );
  late final CurvedAnimation _opacity = CurvedAnimation(
    parent: _fade,
    curve: Motion.enter,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _followMotion(_fade, Motion.of(context));
  }

  @override
  void didUpdateWidget(LoadingTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isLoading && !widget.isLoading) {
      _fade.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _opacity.dispose();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      FadeTransition(opacity: _opacity, child: widget.child);
}

/// A fade in under way when reduced motion turns on ends at once; one that
/// has not started, such as a spinner still waiting out its delay, stays put.
void _followMotion(AnimationController fade, Motion motion) {
  fade.duration = motion.short4;
  if (motion.isReduced && fade.isAnimating) {
    fade.value = fade.upperBound;
  }
}
