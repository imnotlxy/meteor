import 'package:meteor/models/json.dart';
import 'package:meteor/models/verification.dart';

/// Represents a member's current membership state in the room.
enum RoomMemberMembership { joined, invited, banned, left }

/// Represents a member's effective role derived from room power levels.
enum RoomMemberRole { creator, administrator, moderator, user }

/// UI-facing Matrix room member data, with what the current user's power
/// level allows doing to this member.
class RoomMember {
  final String userId;
  final String displayName;
  final String? avatarUrl;
  final RoomMemberMembership membership;
  final RoomMemberRole role;
  final bool isCurrentUser;

  /// Null for the creators of a v12 room, who rank above every level.
  final int? powerLevel;

  final bool canKick;
  final bool canBan;
  final bool canUnban;
  final bool canChangePowerLevel;

  /// [UserVerificationStatus.unknown] for the current user, members no
  /// longer in the room and unencrypted rooms.
  final UserVerificationStatus verification;

  const RoomMember({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
    required this.membership,
    required this.role,
    required this.isCurrentUser,
    this.powerLevel = 0,
    this.canKick = false,
    this.canBan = false,
    this.canUnban = false,
    this.canChangePowerLevel = false,
    this.verification = UserVerificationStatus.unknown,
  });

  bool get hasModerationActions =>
      canKick || canBan || canUnban || canChangePowerLevel;

  /// Decodes `RoomMemberData` from `native/meteor-dto/src/rooms.rs`.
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
      powerLevel: json.integerOrNull('powerLevel'),
      canKick: json.boolean('canKick'),
      canBan: json.boolean('canBan'),
      canUnban: json.boolean('canUnban'),
      canChangePowerLevel: json.boolean('canChangePowerLevel'),
      verification: enumFromJson(
        UserVerificationStatus.values,
        json.string('verification'),
      ),
    );
  }
}

/// A room's members with the room-wide limits on changing power levels.
class RoomMembers {
  final List<RoomMember> members;

  /// Whether the current user's power level allows changing anyone's.
  final bool canChangePowerLevels;

  /// The highest level the current user may grant, which is their own; null
  /// for the creators of a v12 room, who may grant any.
  final int? maxGrantablePowerLevel;

  /// The level of everyone the power levels do not list.
  final int defaultPowerLevel;

  /// Whether the current user's power level lets them notify the whole room
  /// with `@room`.
  final bool canNotifyRoom;

  const RoomMembers({
    required this.members,
    this.canChangePowerLevels = false,
    this.maxGrantablePowerLevel,
    this.defaultPowerLevel = 0,
    this.canNotifyRoom = false,
  });

  /// Decodes `RoomMembersData` from `native/meteor-dto/src/rooms.rs`.
  factory RoomMembers.fromJson(JsonMap json) {
    return RoomMembers(
      members: json.list('members', RoomMember.fromJson),
      canChangePowerLevels: json.boolean('canChangePowerLevels'),
      maxGrantablePowerLevel: json.integerOrNull('maxGrantablePowerLevel'),
      defaultPowerLevel: json.integer('defaultPowerLevel'),
      canNotifyRoom: json.boolean('canNotifyRoom'),
    );
  }
}
