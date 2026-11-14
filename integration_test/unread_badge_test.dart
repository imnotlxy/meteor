import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/launcher_entry_watch.dart';
import 'support/scenario.dart';

void main() {
  scenario(
    'the launcher badge counts what would notify',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final friend = await scenario.homeserver.register('friend');
      final all = await friend.createRoom('Every message', invite: [me]);
      final mentions = await friend.createRoom('Only mentions', invite: [me]);
      final muted = await friend.createRoom('Muted room', invite: [me]);
      final lobby = await friend.createRoom('Lobby', invite: [me]);
      final welcomes = <String, String>{};
      for (final room in [all, mentions, muted, lobby]) {
        await me.join(room);
        welcomes[room] = await friend.sendText(room, 'Welcome');
      }
      await me.notifyMentionsOnlyIn(mentions);
      await me.muteRoom(muted);

      final bus = DBusClient.session();
      addTearDown(bus.close);
      final launcher = await LauncherEntryWatch.start(bus);

      final app = await scenario.launchApp(signedInAs: me);
      final rooms = {
        'Every message': all,
        'Only mentions': mentions,
        'Muted room': muted,
        'Lobby': lobby,
      };
      for (final MapEntry(key: name, value: room) in rooms.entries) {
        await app.tap(find.text(name));
        await app.waitForReadReceipt(
          scenario.homeserver.requests,
          welcomes[room]!,
        );
      }
      await app.waitUntil('no unread rooms', () => launcher.count == 0);

      await friend.sendText(all, 'One');
      await friend.sendText(all, 'Two');
      await friend.sendText(mentions, 'Nothing for you');
      await friend.sendText(mentions, 'Look at this', mentioning: [me]);
      await friend.sendText(muted, 'Quiet');
      await friend.sendText(muted, 'Still quiet', mentioning: [me]);
      await app.waitUntil('a count of three', () => launcher.count == 3);
      expect(launcher.isCountVisible, isTrue);

      final updatesBeforeLauncherStarted = launcher.updates.length;
      await bus.requestName('com.canonical.Unity');
      await app.waitUntil(
        'the count sent to a launcher that started late',
        () => launcher.updates.length > updatesBeforeLauncherStarted,
      );
      expect(launcher.count, 3);

      await app.tap(find.text('Every message'));
      await app.waitUntil('only the mention left', () => launcher.count == 1);

      await app.tap(find.text('Lobby'));
      await friend.sendText(all, 'Three');
      await app.waitUntil('a new message counted', () => launcher.count == 2);
      // Counted messages stay counted by the server when a room's mode changes,
      // so these only drop through the app's own rule.
      await me.notifyMentionsOnlyIn(all);
      await app.waitUntil(
        'a room set to mentions only later',
        () => launcher.count == 1,
      );
      await friend.sendText(all, 'Four', mentioning: [me]);
      await app.waitUntil('its mention counted', () => launcher.count == 2);
      await me.muteRoom(all);
      await app.waitUntil('a room muted later', () => launcher.count == 1);

      await app.tap(find.text('Only mentions'));
      await app.waitUntil('no count left', () => launcher.count == 0);
      expect(launcher.isCountVisible, isFalse);

      expect(launcher.appUris, {'application://cc.lxy.meteor.desktop'});
      // The launcher starting is the one reason to repeat a count.
      expect(launcher.repeatedCounts, 1);
    },
    skip: Platform.isLinux
        ? null
        : 'the launcher badge is checked on D-Bus, which only Linux has',
  );
}
