import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/snapshot_boundary.dart';

/// Shows the app's root page and fades through to the next one when it
/// changes, such as from the login page to the room list: the old page fades
/// out, then the new one fades in while it grows to its full size.
///
/// The old page leaves the tree at once, as it would without the
/// transition, and only a picture of it fades: what it listens to, the
/// input it takes and the work it does end with it, and the new page starts
/// right away. Until the switch is over the new page takes neither pointers
/// nor the focus, so nothing reaches a page that is not on screen yet, and
/// what it asked to focus on its own gets the focus once it is.
///
/// The page shown first, a page that [leavesAtOnce] and one that
/// [entersAtOnce] change without a transition, as does everything under
/// reduced motion or while the app is locked.
class RootPageSwitcher extends StatefulWidget {
  const RootPageSwitcher({
    required this.child,
    this.leavesAtOnce = false,
    this.entersAtOnce = false,
    this.isLocked = false,
    this.screen,
    super.key,
  });

  /// A page that is another one once [Widget.canUpdate] says so.
  final Widget child;

  /// Whether [child] only stands in for the window's first frame, which the
  /// first real page replaces as if it were the first one.
  final bool leavesAtOnce;

  /// Whether nothing of the page before [child] may stay on screen even for
  /// a moment, as when the account it showed signed out: no picture of it is
  /// taken, and that of a switch still running goes at once.
  final bool entersAtOnce;

  /// Whether the lock screen hides the app, which ends a switch that is
  /// running and makes those while it stays switch at once, as a picture of
  /// a page from before would still show when it goes.
  final bool isLocked;

  /// The [SnapshotBoundary] around all that shows with the page, such as the
  /// pages pushed over it that leave with it, of which the picture that
  /// fades is taken; the page alone without one.
  final GlobalKey? screen;

  @override
  State<RootPageSwitcher> createState() => _RootPageSwitcherState();
}

class _RootPageSwitcherState extends State<RootPageSwitcher>
    with SingleTickerProviderStateMixin {
  static const _enteringScale = 0.96;

  final _boundary = GlobalKey(debugLabel: 'RootPageSwitcher');
  late final AnimationController _controller = AnimationController(
    vsync: this,
    value: 1,
  )..addStatusListener(_onStatusChanged);

  ui.Image? _leaving;
  Animation<double> _leavingOpacity = kAlwaysDismissedAnimation;
  Animation<double> _enteringOpacity = kAlwaysCompleteAnimation;
  Animation<double> _enteringSize = const AlwaysStoppedAnimation(1);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced && _leaving != null) {
      _endSwitch();
    }
  }

  @override
  void didUpdateWidget(RootPageSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.entersAtOnce || widget.isLocked) {
      _endSwitch();
    } else if (!Widget.canUpdate(oldWidget.child, widget.child)) {
      _fadeThrough(fromPlaceholder: oldWidget.leavesAtOnce);
    }
  }

  void _fadeThrough({required bool fromPlaceholder}) {
    final motion = Motion.of(context);
    final leave = motion.short2;
    final enter = motion.medium1;
    final total = leave + enter;
    final picture = fromPlaceholder || total == Duration.zero
        ? null
        : SnapshotBoundary.capture(widget.screen ?? _boundary);
    _endSwitch();
    if (picture == null) {
      return;
    }
    _leaving = picture;
    final split = leave.inMicroseconds / total.inMicroseconds;
    final entering = CurveTween(curve: Interval(split, 1, curve: Motion.enter));
    _leavingOpacity = _controller.drive(
      Tween<double>(
        begin: 1,
        end: 0,
      ).chain(CurveTween(curve: Interval(0, split, curve: Motion.exit))),
    );
    _enteringOpacity = _controller.drive(entering);
    _enteringSize = _controller.drive(
      Tween<double>(begin: _enteringScale, end: 1).chain(entering),
    );
    _controller
      ..duration = total
      ..forward(from: 0);
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isCompleted && _leaving != null && mounted) {
      setState(_endSwitch);
    }
  }

  /// Ends a running switch, which shows the new page as it is at rest and
  /// lets input reach it.
  void _endSwitch() {
    final leaving = _leaving;
    if (leaving == null) {
      return;
    }
    _leaving = null;
    leaving.dispose();
    _controller.value = 1;
    WidgetsBinding.instance.addPostFrameCallback((_) => _replayAutofocus());
  }

  /// Asks again for the focus that the new page's autofocus asked for while
  /// the switch held it back, which the focus manager dropped. As at the
  /// first time it only goes where nothing has taken the focus since.
  void _replayAutofocus() {
    if (!mounted || _leaving != null) {
      return;
    }
    void visit(Element element) {
      final widget = element.widget;
      if (widget is Focus && widget.autofocus) {
        Element? child;
        element.visitChildren((first) => child ??= first);
        final node = child == null
            ? null
            : Focus.maybeOf(child!, scopeOk: true, createDependency: false);
        if (node != null) {
          FocusScope.of(element).autofocus(node);
        }
      }
      element.visitChildren(visit);
    }

    context.visitChildElements(visit);
  }

  @override
  void dispose() {
    _leaving?.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final leaving = _leaving;
    return SnapshotBoundary(
      key: _boundary,
      // What shows between the pages, and through them while they fade.
      child: ColoredBox(
        color: Theme.of(context).colorScheme.surface,
        child: Stack(
          fit: StackFit.expand,
          children: [
            FadeTransition(
              opacity: _enteringOpacity,
              child: ScaleTransition(
                scale: _enteringSize,
                child: AbsorbPointer(
                  absorbing: leaving != null,
                  child: ExcludeFocus(
                    excluding: leaving != null,
                    child: widget.child,
                  ),
                ),
              ),
            ),
            if (leaving != null)
              LeavingPicture(image: leaving, opacity: _leavingOpacity),
          ],
        ),
      ),
    );
  }
}
