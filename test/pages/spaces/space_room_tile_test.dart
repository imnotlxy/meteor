import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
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
  final l10n = lookupAppLocalizations(const Locale('en'));

  test('joined rooms need no membership action', () {
    final room = _room(membership: SpaceRoomMembership.joined);

    expect(spaceRoomJoinLabel(room, l10n), isNull);
    expect(canActOnSpaceRoomMembership(room), isFalse);
  });

  test('the action follows the join rule for rooms the user is not in', () {
    expect(spaceRoomJoinLabel(_room(), l10n), 'Join');
    expect(
      spaceRoomJoinLabel(_room(joinAction: SpaceJoinAction.knock), l10n),
      'Ask to join',
    );
    final inviteOnly = _room(joinAction: SpaceJoinAction.unavailable);
    expect(spaceRoomJoinLabel(inviteOnly, l10n), 'Invite only');
    expect(canActOnSpaceRoomMembership(inviteOnly), isFalse);
  });

  test(
    'pending invites can be accepted, pending knocks cannot be repeated',
    () {
      final invited = _room(membership: SpaceRoomMembership.invited);
      expect(spaceRoomJoinLabel(invited, l10n), 'Accept');
      expect(canActOnSpaceRoomMembership(invited), isTrue);

      final knocked = _room(membership: SpaceRoomMembership.knocked);
      expect(spaceRoomJoinLabel(knocked, l10n), 'Requested');
      expect(canActOnSpaceRoomMembership(knocked), isFalse);
    },
  );

  test('labels follow the app language', () {
    final zh = lookupAppLocalizations(
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    expect(spaceRoomJoinLabel(_room(), zh), '加入');
    expect(
      spaceRoomJoinLabel(_room(membership: SpaceRoomMembership.invited), zh),
      '接受',
    );
  });
}
