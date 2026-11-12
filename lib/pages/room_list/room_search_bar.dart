import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/search_clear_button.dart';

/// A search bar for filtering rooms.
///
/// The [controller] belongs to the page, so the single-pane and two-pane
/// layouts show the same query the list is filtered by.
class RoomSearchBar extends StatelessWidget {
  final TextEditingController controller;
  final String? hintText;

  /// Sits beside the bar, at its height.
  final Widget? action;

  /// The height of a Material 3 search bar, which [action] takes too.
  static const height = 56.0;

  const RoomSearchBar({
    super.key,
    required this.controller,
    this.hintText,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final action = this.action;
    final searchBar = SearchBar(
      controller: controller,
      hintText: hintText ?? context.l10n.roomSearchHint,
      leading: const Icon(Icons.search),
      trailing: [
        SearchClearButton(
          controller: controller,
          tooltip: context.l10n.roomSearchClear,
        ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: action == null
          ? searchBar
          // Tab goes from the field straight on to the action, which reading
          // order alone puts elsewhere for being taller than the field.
          : FocusTraversalGroup(
              child: Row(
                children: [
                  Expanded(child: searchBar),
                  const SizedBox(width: 8),
                  action,
                ],
              ),
            ),
    );
  }
}
