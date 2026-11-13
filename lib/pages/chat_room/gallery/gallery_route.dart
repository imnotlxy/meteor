import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/theme/motion.dart';

/// The route of the image gallery. It only keeps time: the gallery itself
/// draws the way in and out, growing the image out of its thumbnail in
/// [thumbnails] while the page below stays where it is, in view.
class GalleryRoute<T> extends PageRoute<T> {
  GalleryRoute({
    required this.builder,
    required Motion motion,
    this.thumbnails,
    super.settings,
  }) : transitionDuration = motion.medium2,
       reverseTransitionDuration = motion.medium1;

  final WidgetBuilder builder;

  /// The thumbnails of the list the gallery was opened from, if it has any.
  final GalleryThumbnails? thumbnails;

  /// How far along its way an image is, from 0 at its thumbnail to 1 in
  /// its place, for the route's [animation] as [parent].
  static CurvedAnimation flightProgress(Animation<double> parent) =>
      CurvedAnimation(
        parent: parent,
        curve: Motion.enter,
        // Run backwards, a curve is seen mirrored: this one speeds up.
        reverseCurve: Motion.exit.flipped,
      );

  @override
  Duration transitionDuration;

  @override
  Duration reverseTransitionDuration;

  /// Ends the way in or out where it is going and makes every later one
  /// instant, for reduced motion turned on while the route is shown.
  void _settle() {
    final controller = this.controller;
    if (controller == null) {
      return;
    }
    transitionDuration = Duration.zero;
    reverseTransitionDuration = Duration.zero;
    controller
      ..duration = Duration.zero
      ..reverseDuration = Duration.zero;
    switch (controller.status) {
      case AnimationStatus.forward:
        controller.value = 1;
      case AnimationStatus.reverse:
        controller.value = 0;
      case AnimationStatus.completed || AnimationStatus.dismissed:
        break;
    }
  }

  bool _showsPageBelow = false;

  /// Whether the page below is drawn although this route is at rest, as it
  /// has to be while the image is dragged away over it.
  set showsPageBelow(bool value) {
    _showsPageBelow = value;
    // On its way in or out a route is seen through already.
    if (overlayEntries.isNotEmpty && animation?.isCompleted == true) {
      overlayEntries.first.opaque = opaque;
    }
  }

  @override
  bool get opaque => !_showsPageBelow;

  /// A hero controller keeps a page out of sight for its first frame, to
  /// measure the heroes in it. The gallery has none, and its thumbnail is
  /// gone from the list in that frame already.
  @override
  set offstage(bool value) {}

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => _SettlesUnderReducedMotion(
    route: this,
    child: Builder(builder: builder),
  );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

/// Settles its [route] once reduced motion is turned on.
class _SettlesUnderReducedMotion extends StatefulWidget {
  const _SettlesUnderReducedMotion({required this.route, required this.child});

  final GalleryRoute<Object?> route;
  final Widget child;

  @override
  State<_SettlesUnderReducedMotion> createState() =>
      _SettlesUnderReducedMotionState();
}

class _SettlesUnderReducedMotionState
    extends State<_SettlesUnderReducedMotion> {
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!Motion.of(context).isReduced) {
      return;
    }
    final route = widget.route;
    // Ending the way out removes the route, which the navigator must not do
    // while this build is under way.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        route._settle();
      }
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
