import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/services/linux_window_frame.dart';

/// Counts the page routes on a navigator, so the header bar knows whether the
/// root page is the one right below it.
class PageDepthObserver extends NavigatorObserver {
  final depth = ValueNotifier<int>(0);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      depth.value++;
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      depth.value--;
    }
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      depth.value--;
    }
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    depth.value +=
        (newRoute is PageRoute ? 1 : 0) - (oldRoute is PageRoute ? 1 : 0);
  }
}

/// Tints the GNU/Linux GtkHeaderBar so it continues the Material surface
/// right below it, following theme, accent and layout changes.
///
/// Pages put [ColorScheme.surface] behind their app bars, except the two-pane
/// room list, whose navigation rail and room list sit directly on the
/// [ColorScheme.surfaceContainer] frame around the inset chat card.
///
/// Until [isReady], the bar keeps the colors the runner restored from the
/// last run, since the theme or layout below may not be final yet.
class LinuxHeaderBarSync extends StatefulWidget {
  const LinuxHeaderBarSync({
    required this.isReady,
    required this.isRoomListRoot,
    required this.pageDepth,
    required this.child,
    super.key,
  });

  final bool isReady;
  final bool isRoomListRoot;
  final ValueListenable<int> pageDepth;
  final Widget child;

  @override
  State<LinuxHeaderBarSync> createState() => _LinuxHeaderBarSyncState();
}

class _LinuxHeaderBarSyncState extends State<LinuxHeaderBarSync> {
  LinuxHeaderBarColors? _sentColors;

  @override
  void initState() {
    super.initState();
    widget.pageDepth.addListener(_sync);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(LinuxHeaderBarSync oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pageDepth != widget.pageDepth) {
      oldWidget.pageDepth.removeListener(_sync);
      widget.pageDepth.addListener(_sync);
    }
    _sync();
  }

  @override
  void dispose() {
    widget.pageDepth.removeListener(_sync);
    super.dispose();
  }

  void _sync() {
    if (!widget.isReady ||
        LinuxWindowFrame.state.value?.isHeaderBarActive != true) {
      return;
    }

    final colorScheme = Theme.of(context).colorScheme;
    final isTwoPaneRoomList =
        widget.isRoomListRoot &&
        widget.pageDepth.value <= 1 &&
        MediaQuery.widthOf(context) >= kTwoPaneBreakpoint;
    final colors = LinuxHeaderBarColors(
      background: isTwoPaneRoomList
          ? colorScheme.surfaceContainer
          : colorScheme.surface,
      foreground: colorScheme.onSurface,
      secondaryForeground: colorScheme.onSurfaceVariant,
      isDark: colorScheme.brightness == Brightness.dark,
    );
    if (colors == _sentColors) {
      return;
    }

    _sentColors = colors;
    unawaited(
      LinuxWindowFrame.setHeaderBarColors(colors).catchError((Object _) {
        _sentColors = null;
      }),
    );
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
