import 'package:meteor/models/room_summary.dart';

/// Which room the previous/next room shortcuts open.
///
/// [shown] are the rooms the list shows, in its order, under its current
/// filter and search. [order] ranks every room by the same order, so that
/// the open room still has a place when the filter hides it, e.g. once
/// reading it dropped it out of the unread filter; the next room is then the
/// one that followed it.
///
/// Stepping to the previous or next room stops at the ends of the list, but
/// looking for one with unread messages wraps around, so that it finds any
/// that is left. Invites cannot be opened and are skipped.
RoomSummary? adjacentRoom({
  required List<RoomSummary> shown,
  required List<String> order,
  required String? currentRoomId,
  required bool forward,
  bool unreadOnly = false,
}) {
  final rank = {for (final (index, id) in order.indexed) id: index};
  final currentRank = currentRoomId == null ? null : rank[currentRoomId];
  bool isCandidate(RoomSummary room) =>
      !room.isInvited &&
      room.id != currentRoomId &&
      (!unreadOnly || room.isUnread);
  bool isAhead(RoomSummary room) {
    if (currentRank == null) {
      return true;
    }
    final roomRank = rank[room.id];
    if (roomRank == null) {
      return false;
    }
    return forward ? roomRank > currentRank : roomRank < currentRank;
  }

  final inDirection = forward ? shown : shown.reversed;
  final ahead = inDirection.where((room) => isCandidate(room) && isAhead(room));
  if (ahead.firstOrNull case final room?) {
    return room;
  }
  if (!unreadOnly) {
    return null;
  }
  return inDirection.where(isCandidate).firstOrNull;
}
