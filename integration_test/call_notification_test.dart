import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/fake_notification_server.dart';
import 'support/calls.dart';
import 'support/scenario.dart';

void main() {
  scenario(
    'a call ringing is notified of, declined from the notification, '
    'and the notification goes once the caller hangs up',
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

      ReceivedNotification? callNotification() => lastCallNotification(server);

      final firstRing = await ring(friend, me, room);
      await app.waitUntil(
        'the notification of the call',
        () => callNotification() != null,
      );
      await app.waitFor(find.textContaining('Incoming voice call'));
      final first = callNotification()!;
      expect(first.summary, 'friend');
      // Nothing made the room a direct chat for the app's account.
      expect(first.body, 'Incoming voice call · Call in Friend');
      expect(first.actions, [
        'default',
        'Open',
        'call-decline',
        'Decline',
        'call-accept',
        'Answer',
      ]);

      await hangUp(friend, room);
      await app.waitUntil(
        'the notification taken back once the caller hung up',
        () => server.closedIds.contains(first.id),
      );
      await app.waitUntil(
        'the incoming call gone from the app',
        () => !find.textContaining('Incoming voice call').tryEvaluate(),
      );
      final hungUp = server.received.length;
      List<ReceivedNotification> notifiedSinceHangUp() => server.received
          .skip(hungUp)
          .where(
            (notification) =>
                notification.hints['category'] ==
                const DBusString('call.incoming'),
          )
          .toList();

      final secondRing = await ring(friend, me, room);
      expect(secondRing, isNot(firstRing));
      await app.waitUntil(
        'the notification of the second call',
        () => callNotification()?.id != first.id,
      );
      final second = callNotification()!;
      await server.invoke(second.id, 'call-decline');
      await app.waitUntil(
        'the notification taken back once declined',
        () => server.closedIds.contains(second.id),
      );
      final decline = await friend.waitForEvent(
        room,
        (event) => declinesRing(event, secondRing),
      );
      expect(decline['sender'], me.userId);
      await app.waitUntil(
        'the declined call gone from the app',
        () => !find.textContaining('Incoming voice call').tryEvaluate(),
      );
      // Whatever the sync after the decline makes of the first ring has been
      // worked out once the message that follows it shows.
      await friend.sendText(room, 'Never mind then');
      await app.waitFor(find.textContaining('Never mind then'));
      expect(
        notifiedSinceHangUp().map((notification) => notification.id),
        [second.id],
        reason: 'the first ring must not ring again once its caller calls anew',
      );
      expect(server.closedIds, contains(second.id));
      expect(find.textContaining('Incoming voice call'), findsNothing);
    },
    skip: Platform.isLinux
        ? null
        : 'its notifications are checked on D-Bus, which only Linux has',
  );
}
