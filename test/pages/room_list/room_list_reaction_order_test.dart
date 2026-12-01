import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

Map<String, Object?> _message(String eventId, int timestamp) => lastMessageJson(
  eventId: eventId,
  preview: {'type': 'text', 'body': 'see you at 8'},
  timestampMillis: timestamp,
  senderId: '@me:localhost',
  senderName: 'Me',
  isOwnMessage: true,
);

Map<String, Object?> _reaction(int timestamp, Map<String, Object?> covered) =>
    lastMessageJson(
      eventId: r'$reaction',
      preview: {'type': 'reaction', 'key': '👍', 'message': covered['preview']},
      timestampMillis: timestamp,
      covered: covered,
    );

Map<String, Object?> _room(String name, Map<String, Object?> lastMessage) =>
    roomJson(
      id: '!${name.toLowerCase()}:localhost',
      name: name,
      lastMessage: lastMessage,
    );

/// Checks that a reaction shown as a room's preview leaves the room where its
/// latest message puts it.
void main() {
  late FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    native = FakeNative(
      rooms: [
        _room('Earlier', _message(r'$earlier', 1000)),
        _room('Later', _message(r'$later', 2000)),
      ],
      responses: {'space_list': <Object>[]},
    );
    MeteorNative.instanceForTesting = native;
    useViewSize(tester, const Size(500, 900));
    final settings = testSettings();
    // The tiles' day-rollover timer is a process-wide singleton; creating it
    // on the real clock keeps it out of the fake clock's pending timers.
    await tester.runAsync(
      () =>
          pumpRoomList(tester, settings: settings, locale: const Locale('en')),
    );
    await tester.pumpAndSettle();
  }

  List<String> listed(WidgetTester tester) => [
    for (final tile in tester.widgetList<RoomTile>(find.byType(RoomTile)))
      tile.room.name,
  ];

  testWidgets('a reaction newer than every message does not move its room', (
    tester,
  ) async {
    await pumpPage(tester);
    expect(listed(tester), ['Later', 'Earlier']);

    native.emitRoom(
      _room('Earlier', _reaction(3000, _message(r'$earlier', 1000))),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Bob reacted with 👍 to your message "see you at 8"',
        findRichText: true,
      ),
      findsOne,
    );
    expect(listed(tester), ['Later', 'Earlier']);

    native.emitRoom(_room('Earlier', _message(r'$newest', 4000)));
    await tester.pumpAndSettle();
    expect(listed(tester), ['Earlier', 'Later']);
  });
}
