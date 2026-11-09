import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/call/call_center.dart';

/// Hands the account's [CallCenter] to the pages, and lets them bring up the
/// call screen. Absent while nobody is signed in.
class CallScope extends InheritedWidget {
  const CallScope({
    super.key,
    required this.center,
    required this.showCallScreen,
    required this.placement,
    required super.child,
  });

  final CallCenter center;
  final VoidCallback showCallScreen;
  final CallScreenPlacement placement;

  static CallScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CallScope>();

  @override
  bool updateShouldNotify(CallScope oldWidget) =>
      center != oldWidget.center ||
      showCallScreen != oldWidget.showCallScreen ||
      placement != oldWidget.placement;
}

/// Lets a page with a detail pane take the call screen into that pane, so
/// that the list next to it stays in view. Without one, the screen covers
/// the whole window.
class CallScreenPlacement {
  NavigatorState? Function()? _navigator;

  /// [navigator] answers, whenever the screen comes up, which navigator to
  /// open it in, or `null` for the app's.
  void attach(NavigatorState? Function() navigator) => _navigator = navigator;

  void detach(NavigatorState? Function() navigator) {
    if (_navigator == navigator) _navigator = null;
  }

  NavigatorState? get navigator => _navigator?.call();
}
