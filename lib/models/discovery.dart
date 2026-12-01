import 'package:meteor/models/space.dart';
import 'package:meteor/models/generated/discover.g.dart';

export 'package:meteor/models/generated/discover.g.dart'
    show DiscoverRoomEntry, RoomPermalinkTarget, RoomPreview;
export 'package:meteor/models/generated/users.g.dart' show DirectChatUserEntry;

/// What the user interface asks of a [DiscoverRoomEntry].
extension DiscoverRoomEntryReading on DiscoverRoomEntry {
  bool get isJoined => membership == SpaceRoomMembership.joined;

  /// Entering takes an accepted request to join rather than a plain join.
  bool get asksToJoin =>
      joinAction == SpaceJoinAction.knock ||
      joinAction == SpaceJoinAction.joinOrKnock;
}
