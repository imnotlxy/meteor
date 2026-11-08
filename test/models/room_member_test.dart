import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/verification.dart';

Map<String, Object?> _memberJson({
  required String membership,
  int? powerLevel = 0,
  bool canKick = false,
  bool canBan = false,
  bool canUnban = false,
  bool canChangePowerLevel = false,
  String verification = 'unknown',
}) => {
  'userId': '@someone:localhost',
  'displayName': 'Someone',
  'avatarUrl': null,
  'membership': membership,
  'role': 'user',
  'isCurrentUser': false,
  'powerLevel': powerLevel,
  'canKick': canKick,
  'canBan': canBan,
  'canUnban': canUnban,
  'canChangePowerLevel': canChangePowerLevel,
  'verification': verification,
};

void main() {
  group('RoomMember.fromJson', () {
    test('decodes banned members with unban permission', () {
      final member = RoomMember.fromJson(
        _memberJson(membership: 'banned', canUnban: true),
      );

      expect(member.membership, RoomMemberMembership.banned);
      expect(member.canUnban, isTrue);
      expect(member.hasModerationActions, isTrue);
    });

    test('decodes members who left the room', () {
      final member = RoomMember.fromJson(_memberJson(membership: 'left'));

      expect(member.membership, RoomMemberMembership.left);
      expect(member.canUnban, isFalse);
      expect(member.hasModerationActions, isFalse);
    });

    test('decodes the power level and moderation actions', () {
      final member = RoomMember.fromJson(
        _memberJson(
          membership: 'joined',
          powerLevel: 50,
          canKick: true,
          canBan: true,
          canChangePowerLevel: true,
        ),
      );

      expect(member.powerLevel, 50);
      expect(member.canKick, isTrue);
      expect(member.canBan, isTrue);
      expect(member.canChangePowerLevel, isTrue);
    });

    test('decodes creators without a power level', () {
      final member = RoomMember.fromJson(
        _memberJson(membership: 'joined', powerLevel: null),
      );

      expect(member.powerLevel, isNull);
    });

    test('decodes how far the member\'s identity is trusted', () {
      final member = RoomMember.fromJson(
        _memberJson(membership: 'joined', verification: 'pinViolation'),
      );

      expect(member.verification, UserVerificationStatus.pinViolation);
      expect(member.verification.isChanged, isTrue);
    });
  });

  test('RoomMembers.fromJson decodes the grantable levels', () {
    final members = RoomMembers.fromJson({
      'members': [_memberJson(membership: 'joined')],
      'canChangePowerLevels': true,
      'maxGrantablePowerLevel': 75,
      'defaultPowerLevel': 0,
      'canNotifyRoom': false,
    });

    expect(members.members, hasLength(1));
    expect(members.canChangePowerLevels, isTrue);
    expect(members.maxGrantablePowerLevel, 75);
    expect(members.defaultPowerLevel, 0);
  });
}
