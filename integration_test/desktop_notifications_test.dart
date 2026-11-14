import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/media_byte_cache.dart';

import '../test/support/fake_notification_server.dart';
import 'support/notify_watch.dart';
import 'support/scenario.dart';

const _avatarRed = 200;

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

Uint8List _solidAvatar() {
  final avatar = img.Image(width: 128, height: 128)
    ..clear(img.ColorRgb8(_avatarRed, 30, 60));
  return img.encodePng(avatar);
}

void main() {
  scenario(
    'desktop notifications reach a server that starts late',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final friend = await scenario.homeserver.register('friend');
      final avatarUrl = await friend.uploadMedia(
        _solidAvatar(),
        contentType: 'image/png',
      );
      await friend.setAvatar(avatarUrl);
      final launch = await friend.createRoom('Launch window', invite: [me]);
      final quiet = await friend.createRoom('Quiet corner', invite: [me]);
      await me.join(launch);
      await me.join(quiet);
      final countdown = await friend.sendText(launch, 'Countdown starts soon');
      final nothing = await friend.sendText(quiet, 'Nothing to see here');

      final notifyCalls = await NotifyWatch.start();
      addTearDown(notifyCalls.stop);

      final app = await scenario.launchApp(signedInAs: me);
      // The server only counts unread messages once the room has been read.
      await app.tap(find.text('Launch window'));
      await app.waitForReadReceipt(scenario.homeserver.requests, countdown);
      await app.waitUntil(
        "the friend's avatar in the chat",
        () =>
            MediaByteCache.instance.bestAvailableBytesFor(
              avatarCacheKey(launch, avatarUrl),
            ) !=
            null,
      );
      await app.tap(find.text('Quiet corner'));
      await app.waitForReadReceipt(scenario.homeserver.requests, nothing);

      // The session bus has no notification server yet, so this call fails, and
      // the error reaching the scenario's zone unhandled would fail it.
      await friend.sendText(launch, 'Nobody is listening');
      await app.waitUntil('a Notify call', () => notifyCalls.calls == 1);

      final bus = DBusClient.session();
      addTearDown(bus.close);
      final server = await FakeNotificationServer.start(bus);

      await friend.sendText(launch, 'T minus ten');
      await app.waitUntil(
        'the first notification',
        () => server.received.isNotEmpty,
      );
      final first = server.received.single;
      expect(first.appName, 'Meteor');
      expect(first.appIcon, 'cc.lxy.meteor');
      expect(first.replacesId, 0);
      expect(first.summary, 'Launch window');
      expect(first.body, contains('T minus ten'));
      expect(first.actions.take(2), ['default', 'Open']);
      expect(first.hints['desktop-entry'], const DBusString('cc.lxy.meteor'));
      expect(first.hints['category'], const DBusString('im.received'));

      final [width, height, rowStride, hasAlpha, bits, channels, pixels] = first
          .hints['image-data']!
          .asStruct();
      expect(width.asInt32(), height.asInt32());
      expect(rowStride.asInt32(), width.asInt32() * 4);
      expect(hasAlpha.asBoolean(), isTrue);
      expect(bits.asInt32(), 8);
      expect(channels.asInt32(), 4);
      expect(pixels.asByteArray().first, closeTo(_avatarRed, 8));

      await friend.sendText(launch, 'T minus five');
      await app.waitUntil(
        'the second notification',
        () => server.received.length == 2,
      );
      final second = server.received.last;
      expect(second.replacesId, first.id);
      expect(second.body, contains('T minus five'));

      await server.click(second.id);
      await app.waitFor(_bubble('T minus five'));
      expect(notifyCalls.calls, 3, reason: 'each message notifies once');
    },
    skip: Platform.isLinux
        ? null
        : 'its notifications are checked on D-Bus, which only Linux has',
  );
}
