import 'package:material_ui/material_ui.dart';

/// Lets Android's back gesture or button close the open menu of the
/// [MenuAnchor] it is built in, as Android's own menus close, instead of
/// leaving the page or the app behind the menu. Flutter's menus close on
/// Escape only.
///
/// The menu takes the back event alone: a [BackScope] of the same page asks
/// [hasOpenMenu] and leaves the event to the menu. Other platforms keep their
/// own behaviour, as blocking the pop would disable iOS's swipe back.
class CloseMenuOnBack extends StatefulWidget {
  final Widget child;

  const CloseMenuOnBack({super.key, required this.child});

  /// Whether a menu of the route [context] belongs to was open when it was
  /// last built. The navigator decides whether to pop from the same built
  /// state, so a back event that a menu takes finds it still recorded open
  /// even after closing it.
  static bool hasOpenMenu(BuildContext context) {
    final route = ModalRoute.of(context);
    return route != null && (_openMenus[route]?.isNotEmpty ?? false);
  }

  @override
  State<CloseMenuOnBack> createState() => _CloseMenuOnBackState();
}

final _openMenus = Expando<Set<_CloseMenuOnBackState>>();

class _CloseMenuOnBackState extends State<CloseMenuOnBack> {
  ModalRoute<Object?>? _route;
  bool _takesBack = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _unregister();
    _takesBack =
        Theme.of(context).platform == TargetPlatform.android &&
        (MenuController.maybeIsOpenOf(context) ?? false);
    _route = ModalRoute.of(context);
    final route = _route;
    if (_takesBack && route != null) {
      (_openMenus[route] ??= {}).add(this);
    }
  }

  void _unregister() {
    final route = _route;
    if (route != null) _openMenus[route]?.remove(this);
  }

  @override
  void dispose() {
    _unregister();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (Theme.of(context).platform != TargetPlatform.android) {
      return widget.child;
    }
    return PopScope<Object?>(
      canPop: !_takesBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) MenuController.maybeOf(context)?.close();
      },
      child: widget.child,
    );
  }
}
