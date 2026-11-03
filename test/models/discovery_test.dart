import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';

void main() {
  test('directory entries tell spaces and joined rooms apart', () {
    final entry = DiscoverRoomEntry.fromJson({
      'roomId': '!club:localhost',
      'name': 'Book Club',
      'alias': '#club:localhost',
      'avatarUrl': null,
      'isSpace': true,
      'membership': 'knocked',
      'joinRule': 'knock',
      'joinAction': 'knock',
      'via': ['remote.example'],
    });

    expect(entry.isSpace, isTrue);
    expect(entry.isJoined, isFalse);
    expect(entry.membership, SpaceRoomMembership.knocked);
    expect(entry.asksToJoin, isTrue);
    expect(entry.alias, '#club:localhost');
    expect(entry.via, ['remote.example']);
  });
}
