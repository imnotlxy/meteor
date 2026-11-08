import 'package:material_ui/material_ui.dart';

/// Whether the route of [context] is the one the user sees on top: the
/// current route of its navigator, held by a route that is current in turn.
///
/// A page in a nested navigator, such as the room list's detail pane, is
/// current there even while a page or dialog covers the whole window, so
/// [ModalRoute.isCurrentOf] alone would count it as seen.
bool isRouteOnTop(BuildContext context) =>
    (ModalRoute.isCurrentOf(context) ?? true) &&
    (context
            .dependOnInheritedWidgetOfExactType<_EnclosingRouteOnTop>()
            ?.isOnTop ??
        true);

/// Placed around a nested navigator, so that [isRouteOnTop] within it also
/// asks the route holding the navigator.
class EnclosingRouteScope extends StatelessWidget {
  const EnclosingRouteScope({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return _EnclosingRouteOnTop(isOnTop: isRouteOnTop(context), child: child);
  }
}

class _EnclosingRouteOnTop extends InheritedWidget {
  const _EnclosingRouteOnTop({required this.isOnTop, required super.child});

  final bool isOnTop;

  @override
  bool updateShouldNotify(_EnclosingRouteOnTop oldWidget) =>
      isOnTop != oldWidget.isOnTop;
}
