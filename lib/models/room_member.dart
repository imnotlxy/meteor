import 'package:meteor/models/json.dart';

/// Represents a member's current membership state in the room.
enum RoomMemberMembership { joined, invited, banned, left }

/// Represents a member's effective role derived from room power levels.
enum RoomMemberRole { creator, administrator, moderator, user }

/// UI-facing Matrix room member data.
class RoomMember {
  final String userId;
  final String displayName;
  final String? avatarUrl;
  final RoomMemberMembership membership;
  final RoomMemberRole role;
  final bool isCurrentUser;

  /// Whether the current user's power level allows lifting this member's ban.
  final bool canUnban;

  const RoomMember({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
    required this.membership,
    required this.role,
    required this.isCurrentUser,
    this.canUnban = false,
  });

  /// Decodes `RoomMemberData` from `native/hub/src/dto/rooms.rs`.
  factory RoomMember.fromJson(JsonMap json) {
    return RoomMember(
      userId: json.string('userId'),
      displayName: json.string('displayName'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      membership: enumFromJson(
        RoomMemberMembership.values,
        json.string('membership'),
      ),
      role: enumFromJson(RoomMemberRole.values, json.string('role')),
      isCurrentUser: json.boolean('isCurrentUser'),
      canUnban: json.boolean('canUnban'),
    );
  }
}
