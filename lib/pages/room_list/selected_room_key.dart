import 'package:material_ui/material_ui.dart';

/// Keeps the selected room's chat page, with its scroll position and draft,
/// when the layout switches between one and two panes. Only the selected
/// room's page is built, and a page that left the tree has lost its state
/// anyway, so only the selected room's key is kept.
class SelectedRoomKey {
  String? _roomId;
  GlobalKey? _key;

  /// The key for [roomId]'s page, replacing the previous room's.
  GlobalKey keyFor(String roomId) {
    final key = _key;
    if (key != null && _roomId == roomId) {
      return key;
    }
    _roomId = roomId;
    return _key = GlobalKey();
  }

  /// The key of [roomId]'s page if it is the one built.
  GlobalKey? keyOf(String roomId) => _roomId == roomId ? _key : null;
}
