import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/app_icon_badge.dart';

/// How much of [room] the app icon counts: what is unread and would notify.
/// A room's mark as unread is a note to self and counts for nothing.
int unreadBadgeCount(RoomSummary room) => switch (room.notificationMode) {
  RoomNotificationMode.mute => 0,
  RoomNotificationMode.mentionsOnly => room.unreadMentionsCount,
  RoomNotificationMode.allMessages =>
    room.unreadCount > room.unreadMentionsCount
        ? room.unreadCount
        : room.unreadMentionsCount,
};

/// Keeps the [AppIconBadge] at the running account's total, telling it only
/// about changes.
class UnreadBadge {
  UnreadBadge({required this._icon, required this._localizations});

  final AppIconBadge _icon;
  final AppLocalizations Function() _localizations;

  /// Null until the room list is known: a few rooms' summaries would add up
  /// to less than the total.
  Map<String, int>? _countsByRoom;
  int _total = 0;

  int? _shownCount;
  String? _shownDescription;

  void setRooms(Iterable<RoomSummary> rooms) {
    final counts = {for (final room in rooms) room.id: unreadBadgeCount(room)};
    _countsByRoom = counts;
    _total = counts.values.fold(0, (total, count) => total + count);
    _show(_total);
  }

  void updateRoom(RoomSummary room) {
    final counts = _countsByRoom;
    if (counts == null) {
      return;
    }
    final count = unreadBadgeCount(room);
    _total += count - (counts[room.id] ?? 0);
    counts[room.id] = count;
    _show(_total);
  }

  void forgetRoom(String roomId) {
    final counts = _countsByRoom;
    if (counts == null) {
      return;
    }
    _total -= counts.remove(roomId) ?? 0;
    _show(_total);
  }

  /// Takes the badge away, for when no account is running. The next account
  /// starts over with its own room list.
  void clear() {
    _countsByRoom = null;
    _show(0);
  }

  /// Rewords the description of a badge that is up.
  void refreshDescription() {
    if (_shownCount case final count?) {
      _show(count);
    }
  }

  void _show(int count) {
    final description = _localizations().appBadgeDescription(count);
    if (count == _shownCount && description == _shownDescription) {
      return;
    }
    _shownCount = count;
    _shownDescription = description;
    _icon.show(count, description: description);
  }
}
