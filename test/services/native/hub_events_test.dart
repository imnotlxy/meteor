import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';

Map<String, Object?> _room(String id, String name) => {
  'id': id,
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 2,
  'joinedMembersCount': 2,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'aliases': <Object?>[],
  'folders': <String>[],
  'heroNames': <Object?>[],
  'notificationMode': 'allMessages',
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
};

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  test(
    'every room list subscriber gets the same rooms, decoded once',
    () async {
      final first = <List<RoomSummary>>[];
      final second = <List<RoomSummary>>[];
      final summaries = <RoomSummary>[];
      final ofRoomB = <RoomSummary>[];
      final subscriptions = [
        HubEvents.roomList.listen(first.add),
        HubEvents.roomList.listen(second.add),
        HubEvents.roomSummary.listen(summaries.add),
        HubEvents.roomUpdates('!b:localhost').listen(ofRoomB.add),
      ];
      final a = _room('!a:localhost', 'A');

      for (final rooms in [
        [a, _room('!b:localhost', 'B')],
        [a, _room('!b:localhost', 'B renamed')],
        [a],
      ]) {
        native.emitRooms(rooms);
        await pumpEventQueue();
      }

      expect(first, hasLength(2));
      expect(second, hasLength(2));
      expect(identical(first[0], second[0]), isTrue);
      expect(identical(first[1], second[1]), isTrue);
      expect([for (final room in first[1]) room.name], ['A']);
      expect([for (final room in summaries) room.name], ['B renamed']);
      expect([for (final room in ofRoomB) room.name], ['B', 'B renamed']);
      expect(identical(first[0][0], first[1][0]), isTrue);
      expect(native.roomRowDecodes, 3);
      expect(() => first[0].add(first[0].first), throwsUnsupportedError);

      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
    },
  );

  test('a change is told once, however many events come for it', () async {
    final summaries = <RoomSummary>[];
    final subscription = HubEvents.roomSummary.listen(summaries.add);
    native.emitRooms([_room('!a:localhost', 'A')]);
    await pumpEventQueue();
    native.setRooms([_room('!a:localhost', 'A renamed')]);

    native
      ..emit('room_list_changed', {'revision': 0, 'wholeList': false})
      ..emit('room_list_changed', {'revision': 0, 'wholeList': false});
    await pumpEventQueue();
    await subscription.cancel();

    expect([for (final room in summaries) room.name], ['A renamed']);
  });
}
