import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

/// Tells [builder] whether any part of this widget lies on screen inside the
/// nearest scrollable, so media can play only while it can be seen. Scrolled
/// lists build items a little beyond their edges, and those count as hidden.
///
/// It measures after frames in which the scrollable scrolled or its content
/// changed size, as reported by [ScrollNotificationObserver] (which every
/// [Scaffold] provides) and the scroll position, and whenever this widget
/// rebuilds. Starts out hidden until the first measurement. A disabled
/// [TickerMode], as on a covered route, also counts as hidden.
class ViewportVisibilityBuilder extends StatefulWidget {
  final Widget Function(BuildContext context, bool isVisible) builder;

  const ViewportVisibilityBuilder({super.key, required this.builder});

  @override
  State<ViewportVisibilityBuilder> createState() =>
      _ViewportVisibilityBuilderState();
}

class _ViewportVisibilityBuilderState extends State<ViewportVisibilityBuilder> {
  ScrollNotificationObserverState? _observer;
  ScrollableState? _scrollable;
  ScrollPosition? _position;
  Size _screenSize = Size.zero;
  bool _isOnScreen = false;
  bool _isCheckScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final observer = ScrollNotificationObserver.maybeOf(context);
    if (!identical(observer, _observer)) {
      _observer?.removeListener(_handleScrollNotification);
      _observer = observer?..addListener(_handleScrollNotification);
    }
    _scrollable = Scrollable.maybeOf(context);
    final position = _scrollable?.position;
    if (!identical(position, _position)) {
      _position?.removeListener(_scheduleCheck);
      _position = position?..addListener(_scheduleCheck);
    }
    _scheduleCheck();
  }

  @override
  void didUpdateWidget(covariant ViewportVisibilityBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    _scheduleCheck();
  }

  @override
  void dispose() {
    _observer?.removeListener(_handleScrollNotification);
    _position?.removeListener(_scheduleCheck);
    super.dispose();
  }

  void _handleScrollNotification(ScrollNotification notification) =>
      _scheduleCheck();

  /// Layout is only settled once the frame is drawn, so measuring waits for
  /// it; any number of requests in one frame measure once.
  void _scheduleCheck() {
    if (_isCheckScheduled) {
      return;
    }
    _isCheckScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _isCheckScheduled = false;
      _check();
    }, debugLabel: 'ViewportVisibilityBuilder.check');
  }

  void _check() {
    if (!mounted) {
      return;
    }
    final isOnScreen = _measure();
    if (isOnScreen != _isOnScreen) {
      setState(() => _isOnScreen = isOnScreen);
    }
  }

  bool _measure() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) {
      return false;
    }
    final bounds = _globalBounds(box);
    if (bounds.isEmpty) {
      return false;
    }
    final screen = Offset.zero & _screenSize;
    if (!bounds.overlaps(screen)) {
      return false;
    }
    final viewport = _scrollable?.context.findRenderObject();
    if (viewport is RenderBox && viewport.attached && viewport.hasSize) {
      return bounds.overlaps(_globalBounds(viewport));
    }
    return true;
  }

  static Rect _globalBounds(RenderBox box) => MatrixUtils.transformRect(
    box.getTransformTo(null),
    Offset.zero & box.size,
  );

  @override
  Widget build(BuildContext context) {
    _screenSize = MediaQuery.sizeOf(context);
    _scheduleCheck();
    return widget.builder(
      context,
      _isOnScreen && TickerMode.valuesOf(context).enabled,
    );
  }
}
