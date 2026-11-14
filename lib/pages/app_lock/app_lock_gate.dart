import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/app_lock/app_lock_screen.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/snapshot_boundary.dart';
import 'package:meteor/widgets/surface_color_probe.dart';

/// Puts the lock screen in place of [child] while the app is locked.
///
/// The app below stays alive, with its pages, dialogs and running work, but
/// is neither painted nor reachable: no frame of a locked app holds a chat,
/// and neither keys nor a screen reader get at what is behind the lock.
///
/// Locking takes effect in the same frame. Unlocking ends the lock screen at
/// once too, and only a picture of it grows and fades away while the app
/// comes forward below it; the app takes no input before the picture is
/// gone.
class AppLockGate extends StatefulWidget {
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
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate>
    with SingleTickerProviderStateMixin {
  final _lockScreen = GlobalKey(debugLabel: 'AppLockGate');
  final _app = GlobalKey(debugLabel: 'AppLockGate app');
  late final AnimationController _unlocking = AnimationController(vsync: this)
    ..addStatusListener(_onUnlockingStatusChanged);
  // In sequence rather than at once: the lock screen grows while it is
  // still opaque enough to see it, and the app grows only once it is
  // uncovered, so neither scale hides inside a cross-fade.
  static const _lockScreenLeaves = Interval(0, 0.5, curve: Motion.exit);
  static const _lockScreenGrows = Interval(
    0,
    0.5,
    curve: Easing.standardDecelerate,
  );
  static const _appComesForward = Interval(
    0.3,
    1,
    curve: Curves.easeInOutCubic,
  );

  late final Animation<double> _lockScreenOpacity = _unlocking.drive(
    Tween<double>(begin: 1, end: 0).chain(CurveTween(curve: _lockScreenLeaves)),
  );
  late final Animation<double> _lockScreenScale = _unlocking.drive(
    Tween<double>(
      begin: 1,
      end: 1.1,
    ).chain(CurveTween(curve: _lockScreenGrows)),
  );
  late final Animation<double> _appScale = _unlocking.drive(
    Tween<double>(
      begin: 0.92,
      end: 1,
    ).chain(CurveTween(curve: _appComesForward)),
  );

  bool? _wasLocked;
  ui.Image? _leavingLockScreen;
  Color? _appGround;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final isLocked = AppLockScope.of(context).isLocked;
    final motion = Motion.of(context);
    if (isLocked) {
      _endUnlocking();
    } else if (_wasLocked == true) {
      _beginUnlocking(motion.medium4);
    } else if (motion.isReduced && _unlocking.isAnimating) {
      _endUnlocking();
    }
    _wasLocked = isLocked;
  }

  void _beginUnlocking(Duration duration) {
    _endUnlocking();
    if (duration == Duration.zero) {
      return;
    }
    final picture = SnapshotBoundary.capture(_lockScreen);
    if (picture == null) {
      return;
    }
    _leavingLockScreen = picture;
    _appGround = _appTopSurfaceColor();
    _unlocking
      ..duration = duration
      ..forward(from: 0);
  }

  /// The app's own ground where it meets the window's top edge, such as the
  /// frame around the panes of a wide layout, which carries on there while
  /// the app is still smaller than the window.
  Color? _appTopSurfaceColor() {
    final app = _app.currentContext?.findRenderObject();
    if (app is! RenderBox || !app.hasSize) {
      return null;
    }
    return surfaceColorAt(app, Offset(app.size.width / 2, 0));
  }

  void _onUnlockingStatusChanged(AnimationStatus status) {
    if (status.isCompleted && _leavingLockScreen != null && mounted) {
      setState(_endUnlocking);
    }
  }

  void _endUnlocking() {
    _unlocking.stop();
    _leavingLockScreen?.dispose();
    _leavingLockScreen = null;
  }

  @override
  void dispose() {
    _endUnlocking();
    _unlocking.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLocked = AppLockScope.of(context).isLocked;
    final leavingLockScreen = _leavingLockScreen;
    return Stack(
      fit: StackFit.expand,
      children: [
        TickerMode(
          enabled: !isLocked,
          child: ExcludeFocus(
            excluding: isLocked || leavingLockScreen != null,
            child: Offstage(
              offstage: isLocked,
              // The app grows from smaller than the window; what it leaves
              // uncovered meanwhile is its own background, not the black of
              // the window. Transparent otherwise, so it paints nothing.
              child: ColoredBox(
                key: _app,
                color: leavingLockScreen == null
                    ? Colors.transparent
                    : _appGround ?? Theme.of(context).colorScheme.surface,
                child: ScaleTransition(
                  scale: leavingLockScreen == null
                      ? kAlwaysCompleteAnimation
                      : _appScale,
                  child: widget.child,
                ),
              ),
            ),
          ),
        ),
        if (isLocked)
          SnapshotBoundary(
            key: _lockScreen,
            // The app's own navigator already has the app's hero controller,
            // which takes one navigator only.
            child: HeroControllerScope.none(
              child: Navigator(
                key: widget.lockNavigatorKey,
                onGenerateInitialRoutes: (navigator, initialRoute) => [
                  PageRouteBuilder<void>(
                    pageBuilder: (context, animation, secondaryAnimation) =>
                        const AppLockScreen(),
                  ),
                ],
              ),
            ),
          )
        else if (leavingLockScreen != null)
          LeavingPicture(
            image: leavingLockScreen,
            opacity: _lockScreenOpacity,
            scale: _lockScreenScale,
            letsPointersThrough: false,
          ),
      ],
    );
  }
}
