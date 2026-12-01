/// The order and the matching rules that every list of rooms shares: the
/// room list itself, the room switcher, and the pickers a message is
/// forwarded or shared to.
library;

import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/favourite_order.dart';

/// A room the user followed to its upgraded successor is listed as that
/// successor; it stays known, so that the successor's link to its history
/// opens it.
bool isListedRoom(RoomSummary room) => !room.isOutdatedVersion;

/// The sections of the room list, from the top.
enum RoomListGroup {
  invites,
  favourites,
  chats,
  lowPriority;

  static RoomListGroup of(RoomSummary room) {
    if (room.isInvited) {
      return invites;
    }
    return switch (room.priority) {
      RoomPriority.favourite => favourites,
      RoomPriority.normal => chats,
      RoomPriority.lowPriority => lowPriority,
    };
  }
}

/// The room with the later latest message first; a room without one counts
/// as the oldest.
int compareByLatestMessage(RoomSummary a, RoomSummary b) {
  final aTime = a.latestMessage?.timestamp ?? _noMessage;
  final bTime = b.latestMessage?.timestamp ?? _noMessage;
  return bTime.compareTo(aTime);
}

final _noMessage = DateTime(1970);

/// Where the room list puts [a] relative to [b]: invites, favourites, the
/// other chats and those of low priority, each by their latest message, the
/// favourites by the order the user gave them first. 0 for rooms it does not
/// tell apart.
int compareListedRooms(RoomSummary a, RoomSummary b) {
  final group = RoomListGroup.of(a);
  final byGroup = group.index.compareTo(RoomListGroup.of(b).index);
  if (byGroup != 0) {
    return byGroup;
  }
  return group == RoomListGroup.favourites
      ? compareFavourites(a, b, compareByLatestMessage)
      : compareByLatestMessage(a, b);
}

/// [rooms] in the room list's order; rooms it does not tell apart keep the
/// order they came in.
List<RoomSummary> sortListedRooms(Iterable<RoomSummary> rooms) {
  final indexed = rooms.indexed.toList()
    ..sort((a, b) {
      final byRoom = compareListedRooms(a.$2, b.$2);
      return byRoom != 0 ? byRoom : a.$1.compareTo(b.$1);
    });
  return [for (final (_, room) in indexed) room];
}

/// The most recently active chat first for a picker of chats to send to,
/// with those without a message last and by name. [pinnedFirst] puts the
/// favourites before every other chat.
int compareSendTargets(
  RoomSummary left,
  RoomSummary right, {
  bool pinnedFirst = false,
}) {
  if (pinnedFirst && left.isPinned != right.isPinned) {
    return left.isPinned ? -1 : 1;
  }
  final leftTime = left.latestMessage?.timestamp;
  final rightTime = right.latestMessage?.timestamp;
  if (leftTime != null && rightTime != null && leftTime != rightTime) {
    return rightTime.compareTo(leftTime);
  }
  if (leftTime != null && rightTime == null) return -1;
  if (leftTime == null && rightTime != null) return 1;
  return left.name.toLowerCase().compareTo(right.name.toLowerCase());
}

/// Whether [room]'s name has [normalizedQuery], which is trimmed and in
/// lower case; an empty one matches every room. [byAddress] also looks in
/// the room's aliases and the user ID of a direct chat's partner.
bool roomMatchesQuery(
  RoomSummary room,
  String normalizedQuery, {
  bool byAddress = false,
}) {
  if (normalizedQuery.isEmpty ||
      room.name.toLowerCase().contains(normalizedQuery)) {
    return true;
  }
  return byAddress &&
      (room.aliases.any(
            (alias) => alias.toLowerCase().contains(normalizedQuery),
          ) ||
          (room.directUserId?.toLowerCase().contains(normalizedQuery) ??
              false));
}

/// The joined chats of [rooms] something can be sent to, in the order of
/// [compareSendTargets]. [writableOnly] leaves out rooms the user may not
/// write in and those replaced by a newer version.
List<RoomSummary> sendTargetRooms(
  Iterable<RoomSummary> rooms, {
  bool writableOnly = false,
  bool pinnedFirst = false,
  bool Function(RoomSummary room)? matches,
}) {
  return rooms
      .where(
        (room) =>
            !room.isInvited &&
            !room.isSpace &&
            (!writableOnly ||
                (room.canSendMessages &&
                    room.successor == null &&
                    !room.isOutdatedVersion)) &&
            (matches == null || matches(room)),
      )
      .toList()
    ..sort(
      (left, right) =>
          compareSendTargets(left, right, pinnedFirst: pinnedFirst),
    );
}
