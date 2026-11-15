import 'package:material_ui/material_ui.dart';

import 'close_menu_on_back.dart';

/// A page's own answer to the system's back gesture or button, such as
/// leaving a space or clearing a selection. Pages use it instead of a bare
/// [PopScope] callback, because every [PopScope] of a route hears a refused
/// pop: [onBack] stays silent while a menu of the page is open, so that back
/// only closes the menu.
class BackScope extends StatelessWidget {
  /// Whether the route may pop without asking [onBack].
  final bool canPop;

  /// Called when a back event the page refused reaches it.
  final VoidCallback onBack;

  final Widget child;

  const BackScope({
    super.key,
    required this.canPop,
    required this.onBack,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      canPop: canPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !CloseMenuOnBack.hasOpenMenu(context)) onBack();
      },
      child: child,
    );
  }
}
