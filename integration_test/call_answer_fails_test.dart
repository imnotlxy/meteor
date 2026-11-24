import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/fake_notification_server.dart';
import 'support/calls.dart';
import 'support/scenario.dart';

void main() {
  scenario(
    'a call answered here does not ring again when joining it fails '
    'and the user hangs up',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final friend = await scenario.homeserver.register('friend');
      final room = await friend.createRoom(
        'Friend',
        invite: [me],
        isDirect: true,
      );
      await me.join(room);
      await friend.sendText(room, 'Calling you in a moment');

      final bus = DBusClient.session();
      addTearDown(bus.close);
      final server = await FakeNotificationServer.start(bus);

      final app = await scenario.launchApp(
        signedInAs: me,
        settings: {'callsEnabled': true},
      );
      await app.waitFor(find.text('Friend'));

      List<ReceivedNotification> callNotifications() => server.received
          .where(
            (notification) =>
                notification.hints['category'] ==
                const DBusString('call.incoming'),
          )
          .toList();

      await ring(friend, me, room);
      await app.waitUntil(
        'the notification of the call',
        () => callNotifications().isNotEmpty,
      );
      final rang = callNotifications().single;
      await app.waitFor(find.textContaining('Incoming voice call'));

      await app.tap(find.text('Answer'));
      // The test homeserver names no SFU, so the join fails.
      await app.waitFor(find.text('Could not join the call'));
      await app.tap(find.byIcon(Icons.call_end).last);

      await friend.sendText(room, 'Did it ring again?');
      await app.waitFor(
        find.textContaining('Did it ring again?', findRichText: true),
      );
      expect(callNotifications().map((notification) => notification.id), [
        rang.id,
      ]);
      expect(find.textContaining('Incoming voice call'), findsNothing);
    },
    skip: Platform.isLinux
        ? null
        : 'its notifications are checked on D-Bus, which only Linux has',
  );
}
