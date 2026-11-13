import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Slides a thread pane, with the divider on its edge, in from the end of
/// the row when it opens and back out when it closes. The pane stays opaque
/// all the way, so the whole of the move shows.
///
/// Only its paint moves. The room's timeline beside it takes its new width
/// at once and is laid out once: it narrows before the pane comes in and
/// widens before the pane leaves over it, so neither of them is laid out
/// again while the pane moves.
///
/// It comes in when it is first built with [isOpening]; a pane that only
/// moves into it, as when the window widens again, is simply there. It
/// leaves when [onClosed] is set, which it calls once the pane is gone. It
/// holds an animation controller only while the pane moves.
class ThreadPaneSlide extends StatefulWidget {
  const ThreadPaneSlide({
    required this.isOpening,
    required this.child,
    this.onClosed,
    super.key,
  });

  final bool isOpening;

  /// Set while the pane closes: it then takes no input and moves out.
  final VoidCallback? onClosed;

  final Widget child;

  bool get isClosing => onClosed != null;

  @override
  State<ThreadPaneSlide> createState() => _ThreadPaneSlideState();
}

class _ThreadPaneSlideState extends State<ThreadPaneSlide>
    with TickerProviderStateMixin {
  AnimationController? _controller;

  /// How much of the pane's width it is still away from its place, from 0
  /// (in place) to 1 (just beyond the end of the row).
  Animation<double> _away = kAlwaysDismissedAnimation;

  bool _hasStarted = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final motion = Motion.of(context);
    if (!_hasStarted) {
      _hasStarted = true;
      if (widget.isClosing) {
        _close(motion);
      } else if (widget.isOpening) {
        _open(motion);
      }
    } else if (motion.isReduced) {
      _finish();
    }
  }

  @override
  void didUpdateWidget(ThreadPaneSlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isClosing && !oldWidget.isClosing) {
      _close(Motion.of(context));
    }
  }

  void _open(Motion motion) {
    if (motion.isReduced) {
      return;
    }
    final controller = _start(motion.medium2);
    // Not the decelerating curve for things coming into view: that one
    // covers two thirds of the way by the second frame, which is often a
    // long one here as the thread is built, so the pane seemed to jump in.
    _away = ReverseAnimation(
      CurvedAnimation(parent: controller, curve: Motion.inPlace),
    );
  }

  void _close(Motion motion) {
    if (motion.isReduced) {
      _away = kAlwaysCompleteAnimation;
      _end();
      return;
    }
    final controller = _start(motion.medium1);
    _away = CurvedAnimation(parent: controller, curve: Motion.exit);
  }

  AnimationController _start(Duration duration) {
    _controller?.dispose();
    final controller = AnimationController(vsync: this, duration: duration)
      ..addStatusListener((status) {
        if (status.isCompleted) {
          setState(_finish);
        }
      });
    unawaited(controller.forward());
    return _controller = controller;
  }

  void _finish() {
    final controller = _controller;
    if (controller == null) {
      return;
    }
    _controller = null;
    controller.dispose();
    _away = widget.isClosing
        ? kAlwaysCompleteAnimation
        : kAlwaysDismissedAnimation;
    _end();
  }

  void _end() {
    if (widget.onClosed case final onClosed?) {
      // Tells the page outside of a build, where it may rebuild.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          onClosed();
        }
      });
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isClosing = widget.isClosing;
    // The pane sits at the end of the row and goes beyond it.
    final towardsEnd = Directionality.of(context) == TextDirection.ltr
        ? 1.0
        : -1.0;
    return ClipRect(
      clipBehavior: _controller == null ? Clip.none : Clip.hardEdge,
      child: AnimatedBuilder(
        animation: _away,
        builder: (context, child) => FractionalTranslation(
          translation: Offset(towardsEnd * _away.value, 0),
          child: child,
        ),
        child: ExcludeSemantics(
          excluding: isClosing,
          child: ExcludeFocus(
            excluding: isClosing,
            child: IgnorePointer(
              ignoring: isClosing,
              child: RepaintBoundary(child: widget.child),
            ),
          ),
        ),
      ),
    );
  }
}
