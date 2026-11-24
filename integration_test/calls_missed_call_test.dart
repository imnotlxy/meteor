import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/calls/calls_pane.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import '../test/support/fake_notification_server.dart';
import 'support/calls.dart';
import 'support/scenario.dart';

void main() {
  scenario('a missed call badges the calls, shows in the call log, opens '
      'where the room shows it, and calls back from there', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom(
      'Friend',
      invite: [me],
      isDirect: true,
    );
    await me.join(room);
    await friend.sendText(room, 'Calling you in a moment');

    // Keeps the ring off the desktop's own notifications, where it has
    // them on D-Bus.
    if (Platform.isLinux) {
      final bus = DBusClient.session();
      addTearDown(bus.close);
      await FakeNotificationServer.start(bus);
    }

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'callsEnabled': true},
    );
    await app.waitFor(find.text('Friend'));

    await ring(friend, me, room);
    await app.waitFor(find.textContaining('Incoming voice call'));
    await hangUp(friend, room);
    await app.waitUntil(
      'the incoming call gone',
      () => !find.textContaining('Incoming voice call').tryEvaluate(),
    );

    final badge = find.byKey(const ValueKey('callsBadge'));
    await app.waitUntil(
      'the calls badged with the missed call',
      () =>
          badge.tryEvaluate() && app.widget<Badge>(badge.first).isLabelVisible,
    );
    expect(
      find.descendant(of: badge.first, matching: find.text('1')),
      findsOneWidget,
    );
    await app.shot('missed-call-badge');

    await app.tap(
      find.descendant(
        of: find.byType(NavigationRail),
        matching: find.text('Calls'),
      ),
    );
    final missed = find.descendant(
      of: find.byType(CallsPane),
      matching: find.textContaining('Missed voice call'),
    );
    await app.waitFor(missed);
    await app.waitUntil(
      'the missed call seen',
      () => !app.widget<Badge>(badge.first).isLabelVisible,
    );
    await app.shot('call-log');

    await app.tap(missed);
    final shownInRoom = find.descendant(
      of: find.byType(ChatRoomPage),
      matching: find.textContaining('Missed voice call'),
    );
    await app.waitFor(shownInRoom);
    await app.shot('call-in-room');

    await app.tap(
      find.descendant(
        of: find.byType(CallsPane),
        matching: find.byTooltip('Call back'),
      ),
    );
    // Nothing in the sandbox answers for the server name, so whether the
    // homeserver offers an SFU stays unknown, and calling back ends where
    // the room's own call button does: the room is not open for calls.
    await app.waitFor(
      find.text('An admin has not turned on calls in this room yet.'),
    );
    await app.shot('call-back');
    await app.tap(find.text('OK'));
  });
}
