import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/support/fake_notification_server.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

/// Scrolls the settings page until [text] is on screen.
Future<void> _reveal(MeteorApp app, String text) async {
  await app.waitUntil(
    '"$text" to be built',
    () => find.text(text, skipOffstage: false).evaluate().isNotEmpty,
  );
  await Scrollable.ensureVisible(
    find.text(text, skipOffstage: false).evaluate().first,
  );
  await app.settle();
}

void main() {
  scenario(
    'group chats set to mentions only notify only for mentions',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final friend = await scenario.homeserver.register('friend');
      final third = await scenario.homeserver.register('third');
      final crew = await friend.createRoom('Crew', invite: [me, third]);
      final lobby = await friend.createRoom('Lobby', invite: [me, third]);
      for (final room in [crew, lobby]) {
        await me.join(room);
        await third.join(room);
      }
      final crewAssembled = await friend.sendText(crew, 'Crew assembled');
      final lobbyOpen = await friend.sendText(lobby, 'Lobby open');

      final bus = DBusClient.session();
      addTearDown(bus.close);
      final server = await FakeNotificationServer.start(bus);

      final app = await scenario.launchApp(signedInAs: me);
      // The server only counts unread messages once the room has been read.
      await app.tap(find.text('Crew'));
      await app.waitForReadReceipt(scenario.homeserver.requests, crewAssembled);
      await app.tap(find.text('Lobby'));
      await app.waitForReadReceipt(scenario.homeserver.requests, lobbyOpen);

      await app.tap(find.byTooltip('Settings'));
      await _reveal(app, 'Notifications');
      await app.tap(find.text('Notifications'));
      await _reveal(app, 'Group chats');
      await app.tap(find.text('Group chats'));
      await app.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Mentions only'),
        ),
      );
      await app.waitFor(
        find.descendant(
          of: find.widgetWithText(ListTile, 'Group chats'),
          matching: find.text('Mentions only'),
        ),
      );
      await app.shot('group-chats-mentions-only');

      for (final ruleId in ['.m.rule.message', '.m.rule.encrypted']) {
        final rule = await me.pushRule('underride', ruleId);
        expect(rule['actions'], isEmpty, reason: ruleId);
        expect(rule['enabled'], isTrue, reason: ruleId);
      }
      for (final ruleId in [
        '.m.rule.room_one_to_one',
        '.m.rule.encrypted_room_one_to_one',
      ]) {
        final rule = await me.pushRule('underride', ruleId);
        expect(rule['actions'], contains('notify'), reason: ruleId);
      }

      await app.tap(find.byTooltip('Back').last);
      await app.tap(find.byTooltip('Back').last);

      // Once the room list shows the plain message, the app has judged it, so
      // a notification for it would be out before the mention's.
      await friend.sendText(crew, 'Routine check');
      await app.waitFor(
        find.textContaining('Routine check', findRichText: true),
      );
      await friend.sendText(crew, 'Report to the bridge', mentioning: [me]);
      await app.waitUntil(
        'the notification of the mention',
        () => server.received.any(
          (notification) => notification.body.contains('Report to the bridge'),
        ),
      );
      expect(
        server.received.where(
          (notification) => notification.body.contains('Routine check'),
        ),
        isEmpty,
      );
    },
    skip: Platform.isLinux
        ? null
        : 'its notifications are checked on D-Bus, which only Linux has',
  );
}
