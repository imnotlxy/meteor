import 'package:meteor/models/json.dart';

/// A public room or space returned by the room directory, or the room an
/// entered address points to.
class DiscoverRoomEntry {
  final String roomId;
  final String name;
  final String alias;
  final String? avatarUrl;
  final bool isSpace;
  final bool isJoined;

  const DiscoverRoomEntry({
    required this.roomId,
    required this.name,
    required this.alias,
    this.avatarUrl,
    this.isSpace = false,
    this.isJoined = false,
  });

  factory DiscoverRoomEntry.fromJson(JsonMap json) {
    return DiscoverRoomEntry(
      roomId: json.string('roomId'),
      name: json.string('name'),
      alias: json.string('alias'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      isSpace: json.boolean('isSpace'),
      isJoined: json.boolean('isJoined'),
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

  /// Decodes `RoomPermalinkData` from `native/hub/src/dto/discover.rs`.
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
