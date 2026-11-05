import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

class _EventsNative extends MeteorNative {
  _EventsNative() : super.forTesting();

  final controller = StreamController<NativeEvent>.broadcast(sync: true);

  @override
  Stream<NativeEvent> get events => controller.stream;
}

Map<String, Object?> _room(String id, String name) => {
  'id': id,
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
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
};

void main() {
  late _EventsNative native;

  setUp(() {
    native = _EventsNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  test(
    'every room list subscriber gets the same rooms, decoded once',
    () async {
      final first = <List<RoomSummary>>[];
      final second = <List<RoomSummary>>[];
      final ofRoomB = <RoomSummary>[];
      final subscriptions = [
        HubEvents.roomList.listen(first.add),
        HubEvents.roomList.listen(second.add),
        HubEvents.roomUpdates('!b:localhost').listen(ofRoomB.add),
      ];

      for (final name in ['B', 'B renamed']) {
        native.controller.add(
          NativeEvent(
            name: 'room_list',
            payload: [_room('!a:localhost', 'A'), _room('!b:localhost', name)],
          ),
        );
      }
      await pumpEventQueue();

      expect(first, hasLength(2));
      expect(second, hasLength(2));
      expect(identical(first[0], second[0]), isTrue);
      expect(identical(first[1], second[1]), isTrue);
      expect(identical(first[0], first[1]), isFalse);
      expect([for (final room in first[1]) room.name], ['A', 'B renamed']);
      expect([for (final room in ofRoomB) room.name], ['B', 'B renamed']);
      expect(identical(ofRoomB[1], first[1][1]), isTrue);
      expect(() => first[0].add(first[0].first), throwsUnsupportedError);

      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
    },
  );
}
