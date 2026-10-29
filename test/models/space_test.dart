import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/space.dart';

void main() {
  test('decodes a hierarchy room the client does not know yet', () {
    final room = SpaceRoom.fromJson({
      'roomId': '!design:localhost',
      'name': 'Design',
      'canonicalAlias': null,
      'topic': 'Mockups',
      'avatarUrl': null,
      'isSpace': true,
      'joinedMembersCount': 1,
      'childrenCount': 3,
      'membership': 'none',
      'joinRule': 'knockRestricted',
      'joinAction': 'joinOrKnock',
      'suggested': true,
      'via': ['localhost'],
    });

    expect(room.isSpace, isTrue);
    expect(room.isJoined, isFalse);
    expect(room.isKnownRoom, isFalse);
    expect(room.joinRule, SpaceJoinRule.knockRestricted);
    expect(room.joinAction, SpaceJoinAction.joinOrKnock);
    expect(room.via, ['localhost']);
    final en = lookupAppLocalizations(const Locale('en'));
    expect(room.membersLabel(en), '1 member');
    expect(room.childrenLabel(en), '3 rooms');
    final zh = lookupAppLocalizations(
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );
    expect(room.membersLabel(zh), '1 位成员');
    expect(room.childrenLabel(zh), '3 个房间');
  });

  test('decodes a space room list snapshot', () {
    final snapshot = SpaceRoomListSnapshot.fromJson({
      'spaceId': '!team:localhost',
      'space': null,
      'rooms': <Object?>[],
      'isLoading': true,
      'endReached': false,
      'canManageChildren': true,
    });

    expect(snapshot.space, isNull);
    expect(snapshot.rooms, isEmpty);
    expect(snapshot.isLoading, isTrue);
    expect(snapshot.canManageChildren, isTrue);
  });
}
