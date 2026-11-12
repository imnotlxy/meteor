import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/app_lock/app_lock_screen.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';

/// Puts the lock screen in place of [child] while the app is locked.
///
/// The app below stays alive, with its pages, dialogs and running work, but
/// is neither painted nor reachable: no frame of a locked app holds a chat,
/// and neither keys nor a screen reader get at what is behind the lock.
class AppLockGate extends StatelessWidget {
  const AppLockGate({
    required this.lockNavigatorKey,
    required this.child,
    super.key,
  });

  /// The navigator of the lock screen, for whoever answers the system's back
  /// button while the app is locked.
  final GlobalKey<NavigatorState> lockNavigatorKey;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final isLocked = AppLockScope.of(context).isLocked;
    return Stack(
      fit: StackFit.expand,
      children: [
        TickerMode(
          enabled: !isLocked,
          child: ExcludeFocus(
            excluding: isLocked,
            child: Offstage(offstage: isLocked, child: child),
          ),
        ),
        if (isLocked)
          // The app's own navigator already has the app's hero controller,
          // which takes one navigator only.
          HeroControllerScope.none(
            child: Navigator(
              key: lockNavigatorKey,
              onGenerateInitialRoutes: (navigator, initialRoute) => [
                PageRouteBuilder<void>(
                  pageBuilder: (context, animation, secondaryAnimation) =>
                      const AppLockScreen(),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
