import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/space.dart';

/// A public room or space returned by the room directory, or the room an
/// entered address points to.
class DiscoverRoomEntry {
  final String roomId;
  final String name;
  final String alias;
  final String? avatarUrl;
  final bool isSpace;

  /// The user's own membership, as far as this client knows it.
  final SpaceRoomMembership membership;

  /// [SpaceJoinRule.unknown] for an address that could not be previewed.
  final SpaceJoinRule joinRule;
  final SpaceJoinAction joinAction;

  /// Servers to join through besides the one in the ID or address, such as
  /// the other server whose directory listed the room.
  final List<String> via;

  const DiscoverRoomEntry({
    required this.roomId,
    required this.name,
    required this.alias,
    this.avatarUrl,
    this.isSpace = false,
    this.membership = SpaceRoomMembership.none,
    this.joinRule = SpaceJoinRule.unknown,
    this.joinAction = SpaceJoinAction.join,
    this.via = const [],
  });

  bool get isJoined => membership == SpaceRoomMembership.joined;

  /// Entering takes an accepted request to join rather than a plain join.
  bool get asksToJoin =>
      joinAction == SpaceJoinAction.knock ||
      joinAction == SpaceJoinAction.joinOrKnock;

  factory DiscoverRoomEntry.fromJson(JsonMap json) {
    return DiscoverRoomEntry(
      roomId: json.string('roomId'),
      name: json.string('name'),
      alias: json.string('alias'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      isSpace: json.boolean('isSpace'),
      membership: enumFromJson(
        SpaceRoomMembership.values,
        json.string('membership'),
      ),
      joinRule: enumFromJson(SpaceJoinRule.values, json.string('joinRule')),
      joinAction: enumFromJson(
        SpaceJoinAction.values,
        json.string('joinAction'),
      ),
      via: json.stringList('via'),
    );
  }
}

/// What can be seen of a room before joining it, besides what the lookup of
/// its address told.
class RoomPreview {
  final String? topic;
  final int? joinedMembers;

  /// The recent messages, oldest first, of a room that lets anyone read its
  /// history; null when it can't be read without joining.
  final List<ChatMessage>? history;

  const RoomPreview({this.topic, this.joinedMembers, this.history});

  /// Decodes `RoomPreviewData` from `native/meteor-dto/src/discover.rs`.
  factory RoomPreview.fromJson(JsonMap json) {
    return RoomPreview(
      topic: json.stringOrNull('topic'),
      joinedMembers: json.integerOrNull('joinedMembers'),
      history: json['history'] == null
          ? null
          : json.list('history', ChatMessage.fromJson),
    );
  }
}

/// What links to a room and its events are built from.
class RoomPermalinkTarget {
  final String roomId;

  /// Preferred over [roomId] for links to the room itself.
  final String? alias;

  /// Servers that can route [roomId] for someone not in the room yet.
  final List<String> via;

  const RoomPermalinkTarget({
    required this.roomId,
    this.alias,
    this.via = const [],
  });

  /// Decodes `RoomPermalinkData` from `native/meteor-dto/src/discover.rs`.
  factory RoomPermalinkTarget.fromJson(JsonMap json) {
    return RoomPermalinkTarget(
      roomId: json.string('roomId'),
      alias: json.stringOrNull('alias'),
      via: json.stringList('via'),
    );
  }
}

/// A user returned by the direct-chat user search.
class DirectChatUserEntry {
  final String displayName;
  final String mxid;
  final String? avatarUrl;

  const DirectChatUserEntry({
    required this.displayName,
    required this.mxid,
    this.avatarUrl,
  });

  factory DirectChatUserEntry.fromJson(JsonMap json) {
    return DirectChatUserEntry(
      displayName: json.string('displayName'),
      mxid: json.string('mxid'),
      avatarUrl: json.stringOrNull('avatarUrl'),
    );
  }
}
