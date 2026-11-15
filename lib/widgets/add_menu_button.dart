import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'close_menu_on_back.dart';

/// One way to add something, offered by an [AddMenuButton].
class AddMenuEntry {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onSelected;

  const AddMenuEntry({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onSelected,
  });
}

/// A tonal square button on the list it adds to, which offers the ways to add
/// something in a menu right below itself. Layouts with a navigation rail use
/// it where narrow ones have a floating action button.
class AddMenuButton extends StatefulWidget {
  static const _menuWidth = 300.0;
  static const _menuGap = 4.0;

  final IconData icon;
  final String tooltip;

  /// The length of the button's sides.
  final double dimension;
  final List<AddMenuEntry> entries;

  const AddMenuButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.dimension,
    required this.entries,
  });

  @override
  State<AddMenuButton> createState() => AddMenuButtonState();
}

class AddMenuButtonState extends State<AddMenuButton> {
  final _controller = MenuController();
  final _buttonFocusNode = FocusNode(debugLabel: 'AddMenuButton');
  final _firstEntryFocusNode = FocusNode(debugLabel: 'AddMenuButton entry');

  @override
  void dispose() {
    _buttonFocusNode.dispose();
    _firstEntryFocusNode.dispose();
    super.dispose();
  }

  void open() => _controller.open();

  /// Opens the menu with its first entry focused, so that whoever asked for
  /// it from the keyboard chooses with the arrow keys and Enter right away.
  void openFromKeyboard() {
    _controller.open();
    _focusFirstEntryOnceBuilt();
  }

  void _focusFirstEntryOnceBuilt() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _controller.isOpen) {
        _firstEntryFocusNode.requestFocus();
      }
    });
  }

  void _toggle() {
    _controller.isOpen ? _controller.close() : _controller.open();
  }

  KeyEventResult _onButtonKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.arrowDown &&
        _controller.isOpen) {
      _firstEntryFocusNode.requestFocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final dimension = widget.dimension;

    return MenuAnchor(
      controller: _controller,
      childFocusNode: _buttonFocusNode,
      // The button sits at the far edge of its list, so the menu lines up
      // with that edge and opens over the list rather than past it.
      alignmentOffset: Offset(
        dimension - AddMenuButton._menuWidth,
        AddMenuButton._menuGap,
      ),
      menuChildren: [
        for (final (index, entry) in widget.entries.indexed)
          _AddMenuItem(
            entry: entry,
            focusNode: index == 0 ? _firstEntryFocusNode : null,
          ),
      ],
      child: CloseMenuOnBack(
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _onButtonKeyEvent,
          child: IconButton.filledTonal(
            focusNode: _buttonFocusNode,
            tooltip: widget.tooltip,
            style: IconButton.styleFrom(
              fixedSize: Size.square(dimension),
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.all(Radius.circular(12)),
              ),
            ),
            onPressed: _toggle,
            icon: Icon(widget.icon),
          ),
        ),
      ),
    );
  }
}

class _AddMenuItem extends StatelessWidget {
  final AddMenuEntry entry;
  final FocusNode? focusNode;

  const _AddMenuItem({required this.entry, this.focusNode});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return MenuItemButton(
      focusNode: focusNode,
      // A menu is as wide as its rows, and has to be of a known width to
      // line up with the far edge of its button.
      style: const ButtonStyle(
        fixedSize: WidgetStatePropertyAll(
          Size.fromWidth(AddMenuButton._menuWidth),
        ),
      ),
      leadingIcon: Icon(entry.icon),
      overflowAxis: Axis.vertical,
      onPressed: entry.onSelected,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(entry.title),
            Text(
              entry.subtitle,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
