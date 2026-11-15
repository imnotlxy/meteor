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
    if (box is! RenderBox || !box.attached || !_isLaidOut(box)) {
      return false;
    }
    final bounds = _globalBounds(box);
    return !bounds.isEmpty &&
        bounds.overlaps(Offset.zero & _screenSize) &&
        isInScrollViewport(context);
  }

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

/// Whether any part of the widget of [context] lay inside the viewport of the
/// nearest scrollable when it was last laid out. Outside a scrollable it only
/// has to have been laid out, and so does every box it is placed in: one
/// that moved into a box that is new since then is placed nowhere yet.
bool isInScrollViewport(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !_isLaidOut(box)) {
    return false;
  }
  final viewport = Scrollable.maybeOf(context)?.context.findRenderObject();
  if (viewport is! RenderBox || !viewport.attached || !_isLaidOut(viewport)) {
    return true;
  }
  return _globalBounds(box).overlaps(_globalBounds(viewport));
}

/// Whether [box] and the boxes it is in have a size, which placing it on the
/// screen asks them for.
bool _isLaidOut(RenderBox box) {
  for (RenderObject? object = box; object != null; object = object.parent) {
    if (object is RenderBox && !object.hasSize) {
      return false;
    }
  }
  return true;
}

Rect _globalBounds(RenderBox box) =>
    MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);

/// Tells [onScrolledAway], while [watch]ing, once the widget of [context] has
/// been scrolled out of the viewport of its scrollable, measured after the
/// frame the scroll led to. For what plays only briefly, so that it listens
/// only while it plays.
class ScrolledAwayWatch {
  ScrolledAwayWatch(this._context, this._onScrolledAway);

  final BuildContext _context;
  final VoidCallback _onScrolledAway;
  ScrollPosition? _position;
  bool _isCheckScheduled = false;

  void watch() {
    if (_position != null) {
      return;
    }
    _position = Scrollable.maybeOf(_context)?.position
      ?..addListener(_scheduleCheck);
  }

  void stop() {
    _position?.removeListener(_scheduleCheck);
    _position = null;
  }

  void _scheduleCheck() {
    if (_isCheckScheduled) {
      return;
    }
    _isCheckScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _isCheckScheduled = false;
      if (_position != null &&
          _context.mounted &&
          !isInScrollViewport(_context)) {
        stop();
        _onScrolledAway();
      }
    }, debugLabel: 'ScrolledAwayWatch.check');
  }
}
