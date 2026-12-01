import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:meteor/app_settings.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import '../test/support/fake_notification_server.dart';
import 'support/headless_device.dart';
import 'support/scenario.dart';

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

Uint8List _picture() => img.encodePng(img.Image(width: 16, height: 16));

void main() {
  scenario(
    'what sync brings is told of once, as the rules and settings say',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final friend = await scenario.homeserver.register('friend');
      final device = await HeadlessDevice.logIn(
        scenario.homeserver.url,
        friend,
      );
      addTearDown(device.close);
      final launch = await friend.createRoom('Launch window', invite: [me]);
      final backlog = await friend.createRoom('Backlog', invite: [me]);
      final quiet = await friend.createRoom('Quiet corner', invite: [me]);
      final open = await friend.createRoom('Open room', invite: [me]);
      final sealed = await friend.createRoom('Sealed room', invite: [me]);
      await friend.enableEncryption(sealed);
      for (final room in [launch, backlog, quiet, open, sealed]) {
        await me.join(room);
      }
      await me.muteRoom(quiet);
      final countdown = await friend.sendText(launch, 'Countdown starts soon');
      final nothing = await friend.sendText(quiet, 'Nothing to see here');
      final opened = await friend.sendText(open, 'Open for business');
      // Unread when the app starts: what piled up while it was away.
      for (var index = 0; index < 5; index++) {
        await friend.sendText(backlog, 'Piled up $index', mentioning: [me]);
      }

      final bus = DBusClient.session();
      addTearDown(bus.close);
      final server = await FakeNotificationServer.start(bus);
      server.capabilities = const ['actions', 'body'];

      final app = await scenario.launchApp(signedInAs: me);
      // The server only counts unread messages once the room has been read.
      await app.tap(find.text('Launch window'));
      await app.waitForReadReceipt(scenario.homeserver.requests, countdown);
      await app.tap(find.text('Quiet corner'));
      await app.waitForReadReceipt(scenario.homeserver.requests, nothing);
      await app.tap(find.text('Open room'));
      await app.waitForReadReceipt(scenario.homeserver.requests, opened);

      Iterable<ReceivedNotification> of(String room) =>
          server.received.where((shown) => shown.summary == room);

      /// The notification of [room] that says [words], which only one
      /// message of this scenario does: whenever it is asked for, before or
      /// after the notification came.
      Future<ReceivedNotification> saying(String room, String words) async {
        bool says(ReceivedNotification shown) => shown.body.contains(words);
        await app.waitUntil(
          'a notification of $room saying "$words"',
          () => of(room).any(says),
        );
        return of(room).lastWhere(says);
      }

      /// The room list shows the message, so sync has brought it. The app
      /// tells of events in the order sync brought them, so whatever is
      /// sent after this and told of was looked at after this message.
      Future<void> listed(String preview) =>
          app.waitFor(find.textContaining(preview, findRichText: true));

      await friend.sendText(launch, 'T minus ten');
      await saying('Launch window', 'T minus ten');
      // Nothing of what was there before the app started.
      expect(of('Backlog'), isEmpty);

      // A muted room and the room open in front tell of nothing: each has
      // its message before the next one is sent, and the one sent last is
      // told of after both were looked at.
      await friend.sendText(quiet, 'Psst over here', mentioning: [me]);
      await listed('Psst over here');
      await friend.sendText(open, 'Right in front of you');
      await app.waitFor(_bubble('Right in front of you'));
      final earlier = await friend.sendText(launch, 'T minus nine');
      await saying('Launch window', 'T minus nine');
      expect(of('Quiet corner'), isEmpty);
      expect(of('Open room'), isEmpty);

      // The device's "mentions only" switch narrows a room set to all
      // messages: the mention comes after the chatter in the same room.
      await app.settings.setNotifyMentionsOnly(true);
      await friend.sendText(launch, 'Chatter nobody asked for');
      await friend.sendText(launch, 'Abort sequence', mentioning: [me]);
      final mention = await saying('Launch window', 'Abort sequence');
      expect(mention.body, isNot(contains('Chatter nobody asked for')));
      await app.settings.setNotifyMentionsOnly(false);

      // A reply shows what it says, without quoting what it replies to.
      await friend.sendText(launch, 'Copy that', replyingTo: earlier);
      final reply = await saying('Launch window', 'Copy that');
      expect(reply.body, isNot(contains('> <')));

      final picture = await friend.uploadMedia(
        _picture(),
        contentType: 'image/png',
      );
      await friend.sendImage(
        launch,
        picture,
        fileName: 'pad.png',
        width: 16,
        height: 16,
      );
      await saying('Launch window', 'Image');

      // Rust words what it tells of in the language the app shows.
      await app.settings.setLanguage(AppLanguage.simplifiedChinese);
      await friend.sendImage(
        launch,
        picture,
        fileName: 'pad.png',
        width: 16,
        height: 16,
      );
      await saying('Launch window', '图片');
      await app.settings.setLanguage(AppLanguage.english);

      // An encrypted message is told of with what it says.
      await device.waitForRoom(sealed);
      await device.sendText(sealed, 'For your eyes only');
      await saying('Sealed room', 'For your eyes only');

      // A redacted message leaves the room's notification, also when a
      // newer message was told of since, which stays.
      final slip = await friend.sendText(launch, 'Launch code 0000');
      await saying('Launch window', 'Launch code 0000');
      await friend.sendText(launch, 'Standing by for launch');
      final both = await saying('Launch window', 'Standing by for launch');
      expect(both.body, contains('Launch code 0000'));
      final shownBefore = of('Launch window').length;
      await friend.redact(launch, slip);
      await app.waitUntil(
        'the redacted message to leave the notification',
        () => of('Launch window').length > shownBefore,
      );
      final without = of('Launch window').last;
      expect(without.body, isNot(contains('Launch code 0000')));
      expect(without.body, contains('Standing by for launch'));
      expect(server.closedIds, isNot(contains(without.id)));
      await app.shot('after-the-redaction');

      // The last one told of goes the same way, and its room's notification
      // with it once nothing is left to show: here the rest stays.
      final last = await friend.sendText(launch, 'Ignition sequence 7');
      await saying('Launch window', 'Ignition sequence 7');
      final shownBeforeLast = of('Launch window').length;
      await friend.redact(launch, last);
      await app.waitUntil(
        'the last message to leave the notification',
        () => of('Launch window').length > shownBeforeLast,
      );
      expect(
        of('Launch window').last.body,
        isNot(contains('Ignition sequence 7')),
      );
      expect(of('Launch window').last.body, contains('Standing by'));

      // All along, nothing was told of the rooms that tell of nothing.
      expect(of('Backlog'), isEmpty);
      expect(of('Quiet corner'), isEmpty);
      expect(of('Open room'), isEmpty);
    },
    skip: Platform.isLinux
        ? null
        : 'its notifications are checked on D-Bus, which only Linux has',
  );
}
