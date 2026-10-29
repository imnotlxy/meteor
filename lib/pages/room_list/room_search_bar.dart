import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';

/// A search bar for filtering rooms with built-in debounce functionality.
class RoomSearchBar extends StatefulWidget {
  final ValueChanged<String> onChanged;
  final String? hintText;

  const RoomSearchBar({super.key, required this.onChanged, this.hintText});

  @override
  State<RoomSearchBar> createState() => _RoomSearchBarState();
}

class _RoomSearchBarState extends State<RoomSearchBar> {
  final TextEditingController _controller = TextEditingController();
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onTextChanged(String value) {
    // Notify immediate UI state changes (like showing/hiding the clear button)
    setState(() {});

    if (_debounce?.isActive ?? false) _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      widget.onChanged(value);
    });
  }

  void _clearSearch() {
    _controller.clear();
    _onTextChanged('');
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: SearchBar(
        controller: _controller,
        onChanged: _onTextChanged,
        hintText: widget.hintText ?? context.l10n.roomSearchHint,
        leading: const Icon(Icons.search),
        trailing: [
          IconButton(
            icon: Icon(Icons.close),
            tooltip: context.l10n.roomSearchClear,
            onPressed: _clearSearch,
          ),
        ],
      ),
    );
  }
}
