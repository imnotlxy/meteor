import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import '../test/support/fake_notification_server.dart';
import 'support/scenario.dart';

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  scenario(
    'notifications stack up, reply, mark as read and jump',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final friend = await scenario.homeserver.register('friend');
      final launch = await friend.createRoom('Launch window', invite: [me]);
      final log = await friend.createRoom('Mission log', invite: [me]);
      final quiet = await friend.createRoom('Quiet corner', invite: [me]);
      await me.join(launch);
      await me.join(log);
      await me.join(quiet);
      await me.notifyMentionsOnlyIn(log);
      final countdown = await friend.sendText(launch, 'Countdown starts soon');
      final logOpened = await friend.sendText(log, 'Log opened');
      final nothing = await friend.sendText(quiet, 'Nothing to see here');

      final bus = DBusClient.session();
      addTearDown(bus.close);
      final server = await FakeNotificationServer.start(bus);
      server.capabilities = const ['actions', 'body', 'inline-reply'];

      final app = await scenario.launchApp(signedInAs: me);
      // The server only counts unread messages once the room has been read.
      await app.tap(find.text('Launch window'));
      await app.waitForReadReceipt(scenario.homeserver.requests, countdown);
      await app.tap(find.text('Mission log'));
      await app.waitForReadReceipt(scenario.homeserver.requests, logOpened);
      await app.tap(find.text('Quiet corner'));
      await app.waitForReadReceipt(scenario.homeserver.requests, nothing);

      Future<ReceivedNotification> nextNotification(String reason) async {
        final count = server.received.length;
        await app.waitUntil(reason, () => server.received.length > count);
        return server.received.last;
      }

      await friend.sendText(launch, 'T minus ten');
      final first = await nextNotification('the first notification');
      expect(first.summary, 'Launch window');
      expect(first.actions, [
        'default',
        'Open',
        'mark-read',
        'Mark as read',
        'inline-reply',
        'Reply',
      ]);
      expect(
        first.hints['x-kde-reply-placeholder-text'],
        const DBusString('Write a reply'),
      );

      final latest = await friend.sendText(launch, 'T minus five');
      final stacked = await nextNotification('the second notification');
      expect(stacked.replacesId, first.id);
      expect(stacked.body, contains('T minus ten'));
      expect(stacked.body, contains('T minus five'));
      await app.shot('stacked-notification');

      final shownBeforeReply = server.received.length;
      await server.reply(stacked.id, 'Copy that');
      await friend.waitForText(launch, 'Copy that');
      await app.waitUntil(
        'the reply in the notification',
        () => server.received.length > shownBeforeReply,
      );
      final replied = server.received.last;
      expect(replied.replacesId, stacked.id);
      expect(replied.body, contains('T minus five'));
      expect(replied.body, contains('Copy that'));
      await app.waitUntil(
        'the room to be read up to the notified message',
        () async => await me.readMarker(launch) == latest,
      );
      expect(server.closedIds, isNot(contains(stacked.id)));
      await server.dismiss(stacked.id);

      final unread = await friend.sendText(launch, 'Hold position');
      final afterReply = await nextNotification(
        'a notification after replying',
      );
      expect(afterReply.body, isNot(contains('T minus')));

      await server.invoke(afterReply.id, 'mark-read');
      await app.waitUntil(
        'the notification marked as read to close',
        () => server.closedIds.contains(afterReply.id),
      );
      await app.waitUntil(
        'the room to be marked as read',
        () async => await me.readMarker(launch) == unread,
      );
      await server.expire(afterReply.id);

      // Only the mention notifies, and the unread messages around it are too
      // many for one screen: only a jump shows it.
      for (var index = 0; index < 40; index++) {
        await friend.sendText(log, 'Before the mention $index');
      }
      await friend.sendText(log, 'Abort sequence', mentioning: [me]);
      final mention = await nextNotification('the notification of the mention');
      expect(mention.summary, 'Mission log');
      for (var index = 0; index < 40; index++) {
        await friend.sendText(log, 'After the mention $index');
      }
      await app.waitFor(
        find.textContaining('After the mention 39', findRichText: true),
      );

      await server.click(mention.id);
      await app.waitFor(_bubble('Abort sequence'));
      await app.shot('jumped-to-the-notified-message');
      expect(_bubble('After the mention 39'), findsNothing);
      expect(_bubble('Before the mention 0'), findsNothing);
    },
    skip: Platform.isLinux
        ? null
        : 'its notifications are checked on D-Bus, which only Linux has',
  );
}
