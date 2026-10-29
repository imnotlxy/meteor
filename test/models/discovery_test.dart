import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/discovery.dart';

void main() {
  test('directory entries tell spaces and joined rooms apart', () {
    final entry = DiscoverRoomEntry.fromJson({
      'roomId': '!club:localhost',
      'name': 'Book Club',
      'alias': '#club:localhost',
      'avatarUrl': null,
      'isSpace': true,
      'isJoined': false,
    });

    expect(entry.isSpace, isTrue);
    expect(entry.isJoined, isFalse);
    expect(entry.alias, '#club:localhost');
  });
}
