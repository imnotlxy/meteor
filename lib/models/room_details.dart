import 'package:meteor/models/json.dart';
import 'package:meteor/models/room_summary.dart';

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
  final RoomNotificationMode notificationMode;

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
    this.notificationMode = RoomNotificationMode.allMessages,
  });

  /// Whether the nickname in this room differs from the account-wide name.
  bool get hasCustomRoomNickname =>
      myRoomNickname != null && myRoomNickname != myGlobalDisplayName;

  RoomDetails withNotificationMode(RoomNotificationMode notificationMode) {
    return RoomDetails(
      id: id,
      name: name,
      topic: topic,
      avatarUrl: avatarUrl,
      isEncrypted: isEncrypted,
      isDirect: isDirect,
      joinedMembersCount: joinedMembersCount,
      myRoomNickname: myRoomNickname,
      myGlobalDisplayName: myGlobalDisplayName,
      notificationMode: notificationMode,
    );
  }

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
      notificationMode: enumFromJson(
        RoomNotificationMode.values,
        json.string('notificationMode'),
      ),
    );
  }
}
