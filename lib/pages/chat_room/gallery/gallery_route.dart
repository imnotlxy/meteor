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

  @override
  final Duration transitionDuration;

  @override
  final Duration reverseTransitionDuration;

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
  ) => builder(context);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}
