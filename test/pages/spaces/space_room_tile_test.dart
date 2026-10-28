import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/spaces/space_room_tile.dart';

SpaceRoom _room({
  SpaceRoomMembership membership = SpaceRoomMembership.none,
  SpaceJoinAction joinAction = SpaceJoinAction.join,
}) => SpaceRoom(
  roomId: '!room:localhost',
  name: 'Room',
  membership: membership,
  joinAction: joinAction,
);

void main() {
  test('joined rooms need no membership action', () {
    final room = _room(membership: SpaceRoomMembership.joined);

    expect(spaceRoomJoinLabel(room), isNull);
    expect(canActOnSpaceRoomMembership(room), isFalse);
  });

  test('the action follows the join rule for rooms the user is not in', () {
    expect(spaceRoomJoinLabel(_room()), 'Join');
    expect(
      spaceRoomJoinLabel(_room(joinAction: SpaceJoinAction.knock)),
      'Ask to join',
    );
    final inviteOnly = _room(joinAction: SpaceJoinAction.unavailable);
    expect(spaceRoomJoinLabel(inviteOnly), 'Invite only');
    expect(canActOnSpaceRoomMembership(inviteOnly), isFalse);
  });

  test(
    'pending invites can be accepted, pending knocks cannot be repeated',
    () {
      final invited = _room(membership: SpaceRoomMembership.invited);
      expect(spaceRoomJoinLabel(invited), 'Accept');
      expect(canActOnSpaceRoomMembership(invited), isTrue);

      final knocked = _room(membership: SpaceRoomMembership.knocked);
      expect(spaceRoomJoinLabel(knocked), 'Requested');
      expect(canActOnSpaceRoomMembership(knocked), isFalse);
    },
  );
}
