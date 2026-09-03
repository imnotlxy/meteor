import 'package:meteor/models/json.dart';

/// A public room returned by the room directory.
class DiscoverRoomEntry {
  final String roomId;
  final String name;
  final String alias;
  final String? avatarUrl;

  const DiscoverRoomEntry({
    required this.roomId,
    required this.name,
    required this.alias,
    this.avatarUrl,
  });

  factory DiscoverRoomEntry.fromJson(JsonMap json) {
    return DiscoverRoomEntry(
      roomId: json.string('roomId'),
      name: json.string('name'),
      alias: json.string('alias'),
      avatarUrl: json.stringOrNull('avatarUrl'),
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
