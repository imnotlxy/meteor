import 'package:material_ui/material_ui.dart';

/// Height of a Material 3 extended FAB, the framework's default
/// `extendedSizeConstraints`; the room list and spaces tests check that the
/// rendered FAB still matches it.
const double extendedFabHeight = 56;

/// Distance from a pane's bottom edge to an end-floating FAB placed by hand in
/// a [Stack], matching where [Scaffold] puts its own end-float FAB.
double floatingFabBottomOffset(BuildContext context) =>
    kFloatingActionButtonMargin + MediaQuery.paddingOf(context).bottom;

/// Bottom padding for a scrollable under an end-floating extended FAB, so the
/// last item scrolls fully above the button with a margin to spare.
double extendedFabClearance(BuildContext context) =>
    floatingFabBottomOffset(context) +
    extendedFabHeight +
    kFloatingActionButtonMargin;
