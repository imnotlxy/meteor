import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/call/call_page.dart';
import 'package:meteor/services/accounts.dart';

import '../test/support/fake_notification_server.dart';
import 'support/calls.dart';
import 'support/scenario.dart';

void main() {
  scenario(
    'the buttons of a call notification left from the account '
    'switched away from decline the call in that account, and answer it '
    'by switching back',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final other = await scenario.homeserver.register('other');
      final friend = await scenario.homeserver.register('friend');
      final room = await friend.createRoom(
        'Friend',
        invite: [me],
        isDirect: true,
      );
      await me.join(room);
      await friend.sendText(room, 'Calling you in a moment');
      await other.createRoom('Observatory');

      final bus = DBusClient.session();
      addTearDown(bus.close);
      final server = await FakeNotificationServer.start(bus);
      // The presses below come before the server gets round to closing the
      // notifications the switch took back, as on a busy desktop.
      server.tellsCloses = false;

      final app = await scenario.launchApp(
        signedInAs: me,
        alsoSignedIn: [other],
        settings: {'callsEnabled': true},
      );
      await app.waitFor(find.text('Friend'));

      Future<ReceivedNotification> ringAndSwitchAway(
        String ringId, {
        ReceivedNotification? before,
      }) async {
        await app.waitUntil('the notification of the call', () {
          final notification = lastCallNotification(server);
          return notification != null && notification.id != before?.id;
        });
        final notification = lastCallNotification(server)!;
        // The call's dialog covers the account switcher, so this stands for a
        // switch the user started just as the call came in, made the way the
        // switcher makes it.
        await AccountsStore.instance.refresh();
        final account = AccountsStore.instance.value.firstWhere(
          (account) => account.userId == other.userId,
        );
        await switchToAccount(account.id);
        await app.waitFor(find.text('Observatory'));
        await app.waitUntil(
          'the notification taken back by the switch',
          () => server.closedIds.contains(notification.id),
        );
        return notification;
      }

      final firstRing = await ring(friend, me, room);
      final first = await ringAndSwitchAway(firstRing);
      await server.invoke(first.id, 'call-decline');
      final decline = await friend.waitForEvent(
        room,
        (event) => declinesRing(event, firstRing),
      );
      expect(decline['sender'], me.userId);
      expect(find.text('Observatory'), findsOneWidget);
      expect(find.text('Friend'), findsNothing);

      await hangUp(friend, room);
      await app.switchTo(me);
      await app.waitFor(find.text('Friend'));
      final secondRing = await ring(friend, me, room);
      final second = await ringAndSwitchAway(secondRing, before: first);
      await server.invoke(second.id, 'call-accept');
      await app.waitFor(find.byType(CallPage));
      await app.shot('answered-in-other-account');
      expect(find.text('Friend', skipOffstage: false), findsWidgets);
      expect(find.text('Observatory', skipOffstage: false), findsNothing);
    },
    skip: Platform.isLinux
        ? null
        : 'its notifications are checked on D-Bus, which only Linux has',
  );
}
