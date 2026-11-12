import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// A row that scrolls sideways when it does not fit, and shows that it does:
/// the edge with more behind it fades out, and under a mouse a button there
/// pages on. A vertical wheel moves the row too, a mouse can drag it, and
/// whatever takes the keyboard focus inside is brought clear of the edges.
///
/// A row that fits is laid out and painted as if this were not around it.
class OverflowScrollRow extends StatefulWidget {
  final EdgeInsetsGeometry padding;
  final Widget child;

  const OverflowScrollRow({
    super.key,
    this.padding = EdgeInsets.zero,
    required this.child,
  });

  @override
  State<OverflowScrollRow> createState() => OverflowScrollRowState();
}

class OverflowScrollRowState extends State<OverflowScrollRow> {
  static const double _fadeWidth = 32;
  static const double _pageButtonSize = 28;
  static const double _pageButtonInset = 4;

  /// Keeps a revealed item out from under the page button and most of the
  /// fade.
  static const double _revealMargin = _pageButtonInset + _pageButtonSize + 8;

  /// A page leaves some of the last one in view to keep one's place by.
  static const double _pageFraction = 0.8;

  final ScrollController _controller = ScrollController();
  final GlobalKey _scrollViewKey = GlobalKey();
  bool _hasHiddenStart = false;
  bool _hasHiddenEnd = false;
  bool _isHovered = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_revealFocused);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_revealFocused);
    _controller.dispose();
    super.dispose();
  }

  /// Scrolls just far enough for [item], a descendant, to be in full view.
  void reveal(BuildContext item, {bool animate = true}) {
    final box = item.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !_controller.hasClients) {
      return;
    }
    final viewport = RenderAbstractViewport.of(box);
    final withMargin = Rect.fromLTRB(
      -_revealMargin,
      0,
      box.size.width + _revealMargin,
      box.size.height,
    );
    final atStart = viewport.getOffsetToReveal(box, 0, rect: withMargin).offset;
    final atEnd = viewport.getOffsetToReveal(box, 1, rect: withMargin).offset;
    final position = _controller.position;
    var target = position.pixels;
    if (target > atStart) {
      target = atStart;
    } else if (target < atEnd) {
      target = atEnd;
    }
    _scrollTo(target, animate: animate);
  }

  void _scrollTo(double offset, {bool animate = true}) {
    final position = _controller.position;
    final target = clampDouble(
      offset,
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (target == position.pixels) {
      return;
    }
    final duration = Motion.of(context).medium1;
    if (!animate || duration == Duration.zero) {
      position.jumpTo(target);
      return;
    }
    position.animateTo(target, duration: duration, curve: Motion.inPlace);
  }

  void _page(int direction) {
    final position = _controller.position;
    _scrollTo(
      position.pixels + direction * position.viewportDimension * _pageFraction,
    );
  }

  void _revealFocused() {
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused == null || !mounted || !_controller.hasClients) {
      return;
    }
    final scrollable = focused.findAncestorStateOfType<ScrollableState>();
    if (scrollable?.position != _controller.position) {
      return;
    }
    reveal(focused);
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_controller.hasClients) {
      return;
    }
    final delta = event.scrollDelta;
    // Sideways scrolling is the scroll view's own business.
    if (delta.dy == 0 || delta.dy.abs() < delta.dx.abs()) {
      return;
    }
    final position = _controller.position;
    final target = clampDouble(
      position.pixels + delta.dy,
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    // At its end the row leaves the wheel to whatever scrolls around it.
    if (target == position.pixels) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (_) => position.pointerScroll(delta.dy),
    );
  }

  bool _onMetrics(ScrollMetrics metrics) {
    final hasHiddenStart = metrics.extentBefore > precisionErrorTolerance;
    final hasHiddenEnd = metrics.extentAfter > precisionErrorTolerance;
    if (hasHiddenStart != _hasHiddenStart || hasHiddenEnd != _hasHiddenEnd) {
      setState(() {
        _hasHiddenStart = hasHiddenStart;
        _hasHiddenEnd = hasHiddenEnd;
      });
    }
    return false;
  }

  /// Only the opacity of [opaque] counts, the mask takes no color from it.
  Shader _edgeFade(Rect bounds, TextDirection textDirection, Color opaque) {
    final fade = math.min(_fadeWidth / bounds.width, 0.5);
    const clear = Colors.transparent;
    return LinearGradient(
      begin: AlignmentDirectional.centerStart,
      end: AlignmentDirectional.centerEnd,
      colors: [
        if (_hasHiddenStart) clear else opaque,
        opaque,
        opaque,
        if (_hasHiddenEnd) clear else opaque,
      ],
      stops: [0, fade, 1 - fade, 1],
    ).createShader(bounds, textDirection: textDirection);
  }

  @override
  Widget build(BuildContext context) {
    final textDirection = Directionality.of(context);
    final opaque = Theme.of(context).colorScheme.surface;
    Widget row = ScrollConfiguration(
      key: _scrollViewKey,
      behavior: ScrollConfiguration.of(context)
          .copyWith(dragDevices: PointerDeviceKind.values.toSet()),
      child: SingleChildScrollView(
        controller: _controller,
        scrollDirection: Axis.horizontal,
        padding: widget.padding,
        child: widget.child,
      ),
    );
    if (_hasHiddenStart || _hasHiddenEnd) {
      // The content itself fades rather than a color over it, so that the
      // edge is right on any background.
      row = ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (bounds) => _edgeFade(bounds, textDirection, opaque),
        child: row,
      );
    }
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) => _onMetrics(notification.metrics),
      child: NotificationListener<ScrollUpdateNotification>(
        onNotification: (notification) => _onMetrics(notification.metrics),
        child: Listener(
          onPointerSignal: _onPointerSignal,
          // Only a mouse hovers, so a touch screen never gets the buttons.
          child: MouseRegion(
            onEnter: (_) => setState(() => _isHovered = true),
            onExit: (_) => setState(() => _isHovered = false),
            child: Stack(
              alignment: AlignmentDirectional.centerStart,
              children: [
                row,
                if (_isHovered && _hasHiddenStart)
                  PositionedDirectional(
                    start: _pageButtonInset,
                    child: _PageButton(
                      key: const ValueKey('pageBack'),
                      icon: Icons.chevron_left,
                      size: _pageButtonSize,
                      onPressed: () => _page(-1),
                    ),
                  ),
                if (_isHovered && _hasHiddenEnd)
                  PositionedDirectional(
                    end: _pageButtonInset,
                    child: _PageButton(
                      key: const ValueKey('pageForward'),
                      icon: Icons.chevron_right,
                      size: _pageButtonSize,
                      onPressed: () => _page(1),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Pages an [OverflowScrollRow] on. Only for the pointer: the keyboard and
/// assistive technology reach what is hidden by moving to it.
class _PageButton extends StatelessWidget {
  final IconData icon;
  final double size;
  final VoidCallback onPressed;

  const _PageButton({
    super.key,
    required this.icon,
    required this.size,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ExcludeSemantics(
      child: ExcludeFocus(
        child: Material(
          color: colorScheme.surfaceContainerHighest,
          shape: const CircleBorder(),
          elevation: 1,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: SizedBox.square(
              dimension: size,
              child: Icon(icon, size: 20, color: colorScheme.onSurfaceVariant),
            ),
          ),
        ),
      ),
    );
  }
}
