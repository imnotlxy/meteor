import 'package:material_ui/material_ui.dart';

/// Counts the page routes on a navigator, so what floats over the pages knows
/// whether the root page is showing.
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
