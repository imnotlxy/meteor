import 'package:material_ui/material_ui.dart';

/// Bottom list padding that keeps the last item scrollable out from under an
/// extended FAB placed 16 from the bottom edge.
const double spacesPaneFabClearance = 16 + 56 + 16;

/// Toolbar-height title row of the spaces pane, matching the room list header
/// in both the single- and two-pane layouts.
class SpacesPaneHeader extends StatelessWidget {
  final String title;
  final VoidCallback? onBack;
  final List<Widget> actions;

  const SpacesPaneHeader({
    super.key,
    required this.title,
    this.onBack,
    this.actions = const [],
  });

  @override
  Widget build(BuildContext context) {
    final onBack = this.onBack;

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
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            ...actions,
          ],
        ),
      ),
    );
  }
}
