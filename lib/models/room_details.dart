import 'package:meteor/models/json.dart';

/// Room-level metadata for the room details page, including the current
/// user's per-room nickname (the `displayname` of their `m.room.member` state).
class RoomDetails {
  final String id;
  final String name;
  final String? topic;
  final String? avatarUrl;
  final bool isEncrypted;
  final bool isDirect;
  final int joinedMembersCount;
  final String? myRoomNickname;
  final String? myGlobalDisplayName;

  const RoomDetails({
    required this.id,
    required this.name,
    this.topic,
    this.avatarUrl,
    required this.isEncrypted,
    required this.isDirect,
    required this.joinedMembersCount,
    this.myRoomNickname,
    this.myGlobalDisplayName,
  });

  /// Whether the nickname in this room differs from the account-wide name.
  bool get hasCustomRoomNickname =>
      myRoomNickname != null && myRoomNickname != myGlobalDisplayName;

  /// Decodes `RoomDetailsData` from `native/hub/src/dto/rooms.rs`.
  factory RoomDetails.fromJson(JsonMap json) {
    return RoomDetails(
      id: json.string('id'),
      name: json.string('name'),
      topic: json.stringOrNull('topic'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      isEncrypted: json.boolean('isEncrypted'),
      isDirect: json.boolean('isDirect'),
      joinedMembersCount: json.integer('joinedMembersCount'),
      myRoomNickname: json.stringOrNull('myRoomNickname'),
      myGlobalDisplayName: json.stringOrNull('myGlobalDisplayName'),
    );
  }
}
