import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/pages/room_list/room_unread_badge.dart';

import '../test/support/fake_notification_server.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

Finder _tileOf(String room) =>
    find.ancestor(of: find.text(room), matching: find.byType(RoomTile));

Finder _preview(String room, String text) => find.descendant(
  of: _tileOf(room),
  matching: find.textContaining(text, findRichText: true),
);

Finder _unreadCount(String room, int count) => find.descendant(
  of: find.descendant(
    of: _tileOf(room),
    matching: find.byType(UnreadCountBadge),
  ),
  matching: find.text('$count'),
);

bool _isAbove(MeteorApp app, String upper, String lower) =>
    app.rectOf(_tileOf(upper)).top < app.rectOf(_tileOf(lower)).top;

void main() {
  scenario('a reaction to my message shows in the room list and moves '
      'nothing', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final harbour = await friend.createRoom('Harbour', invite: [me]);
    await me.join(harbour);
    final lowTide = await me.sendText(harbour, 'Low tide at six');
    final quay = await friend.createRoom('Quay', invite: [me]);
    await me.join(quay);
    await friend.sendText(quay, 'Welcome');

    // Notifications are checked where they go over D-Bus, on Linux.
    FakeNotificationServer? notifications;
    if (Platform.isLinux) {
      final bus = DBusClient.session();
      addTearDown(bus.close);
      notifications = await FakeNotificationServer.start(bus);
    }

    final app = await scenario.launchApp(signedInAs: me);
    // The server only counts unread messages once the room has been read.
    await app.tap(find.text('Harbour'));
    await app.waitUntil(
      'Harbour to be read',
      () async => await me.readMarker(harbour) == lowTide,
    );
    await app.tap(find.text('Quay'));
    await friend.sendText(harbour, 'Noted');
    await friend.sendText(harbour, 'Bring the ropes');
    await friend.sendText(quay, 'Mooring list');
    await app.waitFor(_preview('Harbour', 'Bring the ropes'));
    await app.waitFor(_preview('Quay', 'Mooring list'));
    await app.waitFor(_unreadCount('Harbour', 2));
    await app.waitUntil(
      'Quay above Harbour',
      () => _isAbove(app, 'Quay', 'Harbour'),
    );

    await friend.sendReaction(harbour, lowTide, '👍');
    await app.waitFor(
      _preview(
        'Harbour',
        'friend reacted with 👍 to your message "Low tide at six"',
      ),
    );
    // The row that brought the reaction is the one that would have brought a
    // new place and a new count.
    expect(_isAbove(app, 'Quay', 'Harbour'), isTrue);
    expect(_unreadCount('Harbour', 2), findsOne);
    await app.shot('reaction in the room list');

    await friend.sendText(harbour, 'Tide turned');
    await app.waitFor(_preview('Harbour', 'Tide turned'));
    await app.waitFor(_unreadCount('Harbour', 3));
    await app.waitUntil(
      'Harbour above Quay',
      () => _isAbove(app, 'Harbour', 'Quay'),
    );
    if (notifications == null) {
      return;
    }
    await app.waitUntil(
      'the notification of the message',
      () => notifications!.received.any(
        (notification) => notification.body.contains('Tide turned'),
      ),
    );
    // Notifications come in the order of what they tell of, so one for the
    // reaction would be here before this one.
    expect(
      notifications.received.where(
        (notification) => notification.body.contains('👍'),
      ),
      isEmpty,
    );
  });
}
