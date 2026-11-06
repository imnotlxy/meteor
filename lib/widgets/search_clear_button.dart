import 'package:material_ui/material_ui.dart';

/// Trailing button of a search field, shown only while there is text to clear.
class SearchClearButton extends StatelessWidget {
  final TextEditingController controller;
  final String tooltip;

  /// Runs after [controller] was cleared, for fields that do not listen to it.
  final VoidCallback? onCleared;

  const SearchClearButton({
    super.key,
    required this.controller,
    required this.tooltip,
    this.onCleared,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: controller,
      builder: (context, value, child) {
        if (value.text.isEmpty) {
          return const SizedBox.shrink();
        }
        return IconButton(
          icon: const Icon(Icons.close),
          tooltip: tooltip,
          onPressed: () {
            controller.clear();
            onCleared?.call();
          },
        );
      },
    );
  }
}
