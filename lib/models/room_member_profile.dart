import 'package:meteor/models/json.dart';

/// How a room shows one member, without the rest of `RoomMember`: their
/// room display name (the localpart of their user id if they set none) and
/// avatar.
class RoomMemberProfile {
  final String userId;
  final String displayName;
  final String? avatarUrl;

  const RoomMemberProfile({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
  });

  factory RoomMemberProfile.fromJson(JsonMap json) => RoomMemberProfile(
    userId: json.string('userId'),
    displayName: json.string('displayName'),
    avatarUrl: json.stringOrNull('avatarUrl'),
  );
}

/// Decodes `RoomMemberProfilesData` from `native/meteor-dto/src/rooms.rs`: the
/// profiles found; a user asked for in neither list has no member event in
/// the room, and looking up those in [failedUserIds] may succeed later.
class RoomMemberProfiles {
  final List<RoomMemberProfile> profiles;
  final List<String> failedUserIds;

  const RoomMemberProfiles({
    required this.profiles,
    this.failedUserIds = const [],
  });

  factory RoomMemberProfiles.fromJson(JsonMap json) => RoomMemberProfiles(
    profiles: json.list('profiles', RoomMemberProfile.fromJson),
    failedUserIds: json.stringList('failedUserIds'),
  );
}
