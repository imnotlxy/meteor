import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Toolbar-height title row of the spaces pane, matching the room list header
/// in both the single- and two-pane layouts.
class SpacesPaneHeader extends StatelessWidget {
  final String title;

  /// Fades the title out while the content below shows it already.
  final bool showsTitle;
  final VoidCallback? onBack;
  final List<Widget> actions;

  /// Adds to the list below, after the [actions].
  final Widget? addButton;

  const SpacesPaneHeader({
    super.key,
    required this.title,
    this.showsTitle = true,
    this.onBack,
    this.actions = const [],
    this.addButton,
  });

  @override
  Widget build(BuildContext context) {
    final onBack = this.onBack;
    final addButton = this.addButton;

    return SizedBox(
      height: kToolbarHeight,
      child: Padding(
        padding: EdgeInsetsDirectional.only(
          start: onBack == null ? 16 : 4,
          end: 4,
        ),
        child: Row(
          children: [
            if (onBack != null)
              IconButton(
                tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                icon: const BackButtonIcon(),
                onPressed: onBack,
              ),
            Expanded(
              child: AnimatedOpacity(
                opacity: showsTitle ? 1 : 0,
                duration: Motion.of(context).short3,
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ),
            ...actions,
            if (addButton != null)
              // Ends where the button beside the room search does.
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 4, end: 12),
                child: addButton,
              ),
          ],
        ),
      ),
    );
  }
}
