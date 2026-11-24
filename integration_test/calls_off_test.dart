import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/support/fake_notification_server.dart';
import 'support/calls.dart';
import 'support/scenario.dart';

void main() {
  scenario(
    'with calls off, as they are at first, a call rings nowhere and offers '
    'no way in, until they are turned on, which takes effect at once, also '
    'on the notification of a call that rings',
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

      final app = await scenario.launchApp(signedInAs: me);
      await app.waitFor(find.text('Friend'));
      expect(app.settings.callsEnabled, isFalse);

      await ring(friend, me, room);
      await app.waitUntil(
        'the ring told of as a message',
        () => server.received.isNotEmpty,
      );
      final told = server.received.single;
      expect(told.summary, 'Friend');
      expect(told.hints['category'], isNot(const DBusString('call.incoming')));
      expect(told.actions, isNot(contains('call-accept')));
      expect(find.textContaining('Incoming voice call'), findsNothing);
      final calls = find.descendant(
        of: find.byType(NavigationRail),
        matching: find.text('Calls'),
      );
      expect(calls, findsNothing);

      bool isMessage(ReceivedNotification notification) =>
          notification.summary == 'Friend' &&
          notification.hints['category'] != const DBusString('call.incoming');

      await app.settings.setCallsEnabled(true);
      await app.waitUntil(
        'the message taken back for the notification of the call',
        () =>
            server.closedIds.contains(told.id) &&
            lastCallNotification(server) != null,
      );
      final callTold = lastCallNotification(server)!;

      await app.settings.setCallsEnabled(false);
      await app.waitUntil(
        'the notification of the call taken back for a message',
        () =>
            server.closedIds.contains(callTold.id) &&
            server.received.skip(1).any(isMessage),
      );
      final callNotifications = server.received
          .where((notification) => !isMessage(notification))
          .length;

      await app.tap(find.text('Friend'));
      final ongoing = find.text('Voice call in progress');
      await app.waitFor(ongoing);
      final join = find.widgetWithText(FilledButton, 'Join');
      expect(join, findsNothing);
      await app.shot('calls-off-room');

      await app.settings.setCallsEnabled(true);
      await app.waitFor(join);
      await app.waitFor(calls);
      await app.waitFor(find.textContaining('Incoming voice call'));
      await app.waitUntil(
        'the notification of the call',
        () =>
            server.received
                .where((notification) => !isMessage(notification))
                .length >
            callNotifications,
      );
      expect(lastCallNotification(server)!.actions, contains('call-accept'));
      await app.shot('calls-on-room');

      await hangUp(friend, room);
      await app.waitUntil(
        'the incoming call gone from the app',
        () => !find.textContaining('Incoming voice call').tryEvaluate(),
      );
    },
    skip: Platform.isLinux
        ? null
        : 'its notifications are checked on D-Bus, which only Linux has',
  );
}
