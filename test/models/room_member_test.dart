import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_member.dart';

void main() {
  group('RoomMember.fromJson', () {
    test('decodes banned members with unban permission', () {
      final member = RoomMember.fromJson({
        'userId': '@spammer:localhost',
        'displayName': 'Spammer',
        'avatarUrl': null,
        'membership': 'banned',
        'role': 'user',
        'isCurrentUser': false,
        'canUnban': true,
      });

      expect(member.membership, RoomMemberMembership.banned);
      expect(member.canUnban, isTrue);
    });

    test('decodes members who left the room', () {
      final member = RoomMember.fromJson({
        'userId': '@former:localhost',
        'displayName': 'Former',
        'avatarUrl': null,
        'membership': 'left',
        'role': 'user',
        'isCurrentUser': false,
        'canUnban': false,
      });

      expect(member.membership, RoomMemberMembership.left);
      expect(member.canUnban, isFalse);
    });
  });
}
