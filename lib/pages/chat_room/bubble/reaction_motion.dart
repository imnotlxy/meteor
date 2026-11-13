import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/viewport_visibility.dart';

/// How the emoji of a chip answers the user's own reaction: it hops when the
/// reaction is added and dips when it is taken back.
enum ReactionPulse { added, removed }

/// Plays [pulse] on [child] each time [serial] changes, and when it comes
/// into being with a [serial] other than zero. Rests without a transform, and
/// stays at rest under reduced motion, while [animates] is false and once it
/// is scrolled out of view; a pulse that is playing then ends at once.
class ReactionPulseTransition extends StatefulWidget {
  const ReactionPulseTransition({
    super.key,
    required this.serial,
    required this.pulse,
    this.animates = true,
    required this.child,
  });

  final int serial;
  final ReactionPulse pulse;
  final bool animates;
  final Widget child;

  @override
  State<ReactionPulseTransition> createState() =>
      _ReactionPulseTransitionState();
}

class _ReactionPulseTransitionState extends State<ReactionPulseTransition>
    with TickerProviderStateMixin {
  static const double _hopHeight = 7;

  static final _hopScale = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(
        begin: 1.0,
        end: 1.5,
      ).chain(CurveTween(curve: Easing.standardDecelerate)),
      weight: 35,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 1.5,
        end: 0.92,
      ).chain(CurveTween(curve: Easing.standard)),
      weight: 35,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 0.92,
        end: 1.0,
      ).chain(CurveTween(curve: Easing.standardDecelerate)),
      weight: 30,
    ),
  ]);
  static final _hopLift = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(
        begin: 0.0,
        end: -_hopHeight,
      ).chain(CurveTween(curve: Easing.standardDecelerate)),
      weight: 35,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: -_hopHeight,
        end: 0.0,
      ).chain(CurveTween(curve: Easing.standardAccelerate)),
      weight: 35,
    ),
    TweenSequenceItem(tween: ConstantTween(0.0), weight: 30),
  ]);
  static final _dipScale = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(
        begin: 1.0,
        end: 0.72,
      ).chain(CurveTween(curve: Easing.standardDecelerate)),
      weight: 40,
    ),
    TweenSequenceItem(
      tween: Tween(
        begin: 0.72,
        end: 1.0,
      ).chain(CurveTween(curve: Easing.standard)),
      weight: 60,
    ),
  ]);

  /// Only there while the pulse plays, so a chip at rest carries none.
  AnimationController? _controller;
  late final _scrolledAway = ScrolledAwayWatch(context, () => setState(_stop));
  bool _hasDependencies = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_hasDependencies) {
      _hasDependencies = true;
      if (widget.serial != 0 && widget.animates) {
        _play();
      }
    } else if (Motion.of(context).isReduced) {
      _stop();
    }
  }

  @override
  void didUpdateWidget(ReactionPulseTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.animates) {
      _stop();
    } else if (oldWidget.serial != widget.serial) {
      _play();
    }
  }

  void _play() {
    _stop();
    final motion = Motion.of(context);
    final duration = switch (widget.pulse) {
      ReactionPulse.added => motion.medium4,
      ReactionPulse.removed => motion.short4,
    };
    if (duration == Duration.zero) {
      return;
    }
    _controller = AnimationController(vsync: this, duration: duration)
      ..addListener(_onTick)
      ..addStatusListener(_onStatus)
      ..forward();
    _scrolledAway.watch();
  }

  void _onTick() => setState(() {});

  void _onStatus(AnimationStatus status) {
    if (status.isCompleted) {
      setState(_stop);
    }
  }

  void _stop() {
    _controller?.dispose();
    _controller = null;
    _scrolledAway.stop();
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null) {
      return widget.child;
    }
    final (scale, lift) = switch (widget.pulse) {
      ReactionPulse.added => (
        _hopScale.evaluate(controller),
        _hopLift.evaluate(controller),
      ),
      ReactionPulse.removed => (_dipScale.evaluate(controller), 0.0),
    };
    return Transform.translate(
      offset: Offset(0, lift),
      child: Transform.scale(scale: scale, child: widget.child),
    );
  }
}

/// The count of a chip, which is not shown for a single reaction. A count
/// that changes rolls: up when it grows, down when it shrinks. One that
/// changes while [animates] is false, or out of view, is simply there, and
/// a roll that is playing then ends at once; so does one scrolled out of
/// view. At rest it is only the text, as most chips are never touched while
/// they are on screen.
class ReactionCount extends StatefulWidget {
  const ReactionCount({
    super.key,
    required this.count,
    required this.style,
    this.animates = true,
  });

  final int count;
  final TextStyle? style;
  final bool animates;

  @override
  State<ReactionCount> createState() => _ReactionCountState();
}

class _ReactionCountState extends State<ReactionCount>
    with TickerProviderStateMixin {
  /// Only there while the count rolls.
  AnimationController? _roll;
  late final _scrolledAway = ScrolledAwayWatch(context, () => setState(_stop));

  /// The count rolling out, while the roll plays.
  int? _previous;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      _stop();
    }
  }

  @override
  void didUpdateWidget(ReactionCount oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.animates) {
      _stop();
      return;
    }
    if (oldWidget.count == widget.count) {
      return;
    }
    _stop();
    final duration = Motion.of(context).medium1;
    if (duration == Duration.zero) {
      return;
    }
    _previous = oldWidget.count;
    _roll = AnimationController(vsync: this, duration: duration)
      ..addListener(_onTick)
      ..addStatusListener(_onStatus)
      ..forward();
    _scrolledAway.watch();
  }

  void _onTick() => setState(() {});

  void _onStatus(AnimationStatus status) {
    if (status.isCompleted) {
      setState(_stop);
    }
  }

  void _stop() {
    _roll?.dispose();
    _roll = null;
    _previous = null;
    _scrolledAway.stop();
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  Widget _label(int count) => count > 1
      ? Padding(
          padding: const EdgeInsetsDirectional.only(start: 4),
          child: Text(count.toString(), style: widget.style),
        )
      : const SizedBox.shrink();

  @override
  Widget build(BuildContext context) {
    final previous = _previous;
    final roll = _roll;
    if (previous == null || roll == null) {
      return _label(widget.count);
    }
    final motion = Motion.of(context);
    final progress = Motion.inPlace.transform(roll.value);
    final widthProgress = Interval(
      0,
      motion.short4.inMicroseconds / motion.medium1.inMicroseconds,
      curve: Motion.inPlace,
    ).transform(roll.value);
    final rise = widget.count > previous ? 1.0 : -1.0;
    return _RollingLabels(
      widthProgress: widthProgress,
      textDirection: Directionality.of(context),
      children: [
        FractionalTranslation(
          translation: Offset(0, -rise * progress),
          child: Opacity(opacity: 1 - progress, child: _label(previous)),
        ),
        FractionalTranslation(
          translation: Offset(0, rise * (1 - progress)),
          child: Opacity(opacity: progress, child: _label(widget.count)),
        ),
      ],
    );
  }
}

/// Lays the outgoing and the incoming label over each other at the start,
/// as wide as [widthProgress] of the way from the first to the second, and
/// clips them to that.
class _RollingLabels extends MultiChildRenderObjectWidget {
  const _RollingLabels({
    required this.widthProgress,
    required this.textDirection,
    required super.children,
  });

  final double widthProgress;
  final TextDirection textDirection;

  @override
  _RenderRollingLabels createRenderObject(BuildContext context) =>
      _RenderRollingLabels(widthProgress, textDirection);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderRollingLabels renderObject,
  ) {
    renderObject
      ..widthProgress = widthProgress
      ..textDirection = textDirection;
  }
}

class _RollingLabelParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderRollingLabels extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _RollingLabelParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _RollingLabelParentData> {
  _RenderRollingLabels(this._widthProgress, this._textDirection);

  double _widthProgress;
  set widthProgress(double value) {
    if (value != _widthProgress) {
      _widthProgress = value;
      markNeedsLayout();
    }
  }

  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (value != _textDirection) {
      _textDirection = value;
      markNeedsLayout();
    }
  }

  final _clip = LayerHandle<ClipRectLayer>();

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _RollingLabelParentData) {
      child.parentData = _RollingLabelParentData();
    }
  }

  Size _sizeFor(BoxConstraints constraints, Size Function(RenderBox) sizeOf) {
    final outgoing = sizeOf(firstChild!);
    final incoming = sizeOf(lastChild!);
    return constraints.constrain(
      Size(
        lerpDouble(outgoing.width, incoming.width, _widthProgress)!,
        math.max(outgoing.height, incoming.height),
      ),
    );
  }

  BoxConstraints _childConstraints(BoxConstraints constraints) =>
      BoxConstraints(maxHeight: constraints.maxHeight);

  @override
  Size computeDryLayout(BoxConstraints constraints) => _sizeFor(
    constraints,
    (child) => child.getDryLayout(_childConstraints(constraints)),
  );

  @override
  double computeMinIntrinsicWidth(double height) => lerpDouble(
    firstChild!.getMinIntrinsicWidth(height),
    lastChild!.getMinIntrinsicWidth(height),
    _widthProgress,
  )!;

  @override
  double computeMaxIntrinsicWidth(double height) => lerpDouble(
    firstChild!.getMaxIntrinsicWidth(height),
    lastChild!.getMaxIntrinsicWidth(height),
    _widthProgress,
  )!;

  @override
  double computeMinIntrinsicHeight(double width) => math.max(
    firstChild!.getMinIntrinsicHeight(double.infinity),
    lastChild!.getMinIntrinsicHeight(double.infinity),
  );

  @override
  double computeMaxIntrinsicHeight(double width) => math.max(
    firstChild!.getMaxIntrinsicHeight(double.infinity),
    lastChild!.getMaxIntrinsicHeight(double.infinity),
  );

  @override
  void performLayout() {
    final childConstraints = _childConstraints(constraints);
    size = _sizeFor(constraints, (child) {
      child.layout(childConstraints, parentUsesSize: true);
      return child.size;
    });
    for (var child = firstChild; child != null; child = childAfter(child)) {
      final dx = switch (_textDirection) {
        TextDirection.ltr => 0.0,
        TextDirection.rtl => size.width - child.size.width,
      };
      (child.parentData! as _RollingLabelParentData).offset = Offset(
        dx,
        (size.height - child.size.height) / 2,
      );
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    _clip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      defaultPaint,
      oldLayer: _clip.layer,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}
