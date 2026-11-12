import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/route_on_top.dart';
import 'package:meteor/widgets/veil_transition.dart';

/// The detail pane of the room list's list-detail layout, with a navigator
/// of its own: pages opened from the room or for the list, such as room
/// details or settings, open inside the pane, and the list stays in view.
///
/// [child] is what the pane shows under those pages, the selected room or a
/// placeholder. [onHistoryChanged] tells, whenever pages open or close in the
/// pane, whether the pane wants to handle back: to close a page, or because
/// the shown page asks for it.
class DetailPaneNavigator extends StatelessWidget {
  const DetailPaneNavigator({
    required this.navigatorKey,
    required this.onHistoryChanged,
    required this.child,
    super.key,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final ValueChanged<bool> onHistoryChanged;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return EnclosingRouteScope(
      child: _DetailPaneRootContent(
        content: child,
        // The app learns about back handling from the route holding the
        // pane, whose pop scope follows these notifications; one from the
        // pane telling it there is nothing to pop would override that.
        child: NotificationListener<NavigationNotification>(
          onNotification: (notification) {
            // A page's own pop scope tells only about that page, even while
            // there are pages to close under it.
            final canPop = navigatorKey.currentState?.canPop() ?? false;
            onHistoryChanged(notification.canHandlePop || canPop);
            return true;
          },
          // A route's barrier hides from assistive technology whatever was
          // painted before it in its container, which without one of its own
          // is the list beside the pane.
          child: Semantics(
            container: true,
            child: Navigator(
              key: navigatorKey,
              onGenerateInitialRoutes: (navigator, initialRoute) => [
                PageRouteBuilder<void>(
                  transitionDuration: Duration.zero,
                  reverseTransitionDuration: Duration.zero,
                  pageBuilder: (context, animation, secondaryAnimation) =>
                      const _DetailPaneRoot(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Routes build their page once, so the root page reads its content from
/// here and is rebuilt whenever it changes.
class _DetailPaneRootContent extends InheritedWidget {
  const _DetailPaneRootContent({required this.content, required super.child});

  final Widget content;

  @override
  bool updateShouldNotify(_DetailPaneRootContent oldWidget) =>
      content != oldWidget.content;
}

class _DetailPaneRoot extends StatelessWidget {
  const _DetailPaneRoot();

  @override
  Widget build(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<_DetailPaneRootContent>()!
        .content;
  }
}

/// What the detail pane shows under its pages, faded in whenever it is
/// replaced: [contentId] tells one room, or the placeholder, from the next.
/// What was there before is taken away at once rather than faded out, so
/// that no two timelines are ever laid out together.
///
/// The pane is a plain surface, which is what lets a [VeilTransition] do the
/// fading.
class DetailPaneContent extends StatefulWidget {
  const DetailPaneContent({
    required this.contentId,
    required this.child,
    super.key,
  });

  final String? contentId;
  final Widget child;

  @override
  State<DetailPaneContent> createState() => _DetailPaneContentState();
}

class _DetailPaneContentState extends State<DetailPaneContent>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(
    vsync: this,
    value: 1,
  );
  late final CurvedAnimation _opacity = CurvedAnimation(
    parent: _fade,
    curve: Motion.enter,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final motion = Motion.of(context);
    _fade.duration = motion.short3;
    if (motion.isReduced) {
      _fade.value = 1;
    }
  }

  @override
  void didUpdateWidget(DetailPaneContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.contentId == oldWidget.contentId) {
      return;
    }
    if (_fade.duration != Duration.zero) {
      _fade.forward(from: 0);
    } else {
      _fade.value = 1;
    }
  }

  @override
  void dispose() {
    _opacity.dispose();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => VeilTransition(
    shown: _opacity,
    color: Theme.of(context).colorScheme.surface,
    child: widget.child,
  );
}
