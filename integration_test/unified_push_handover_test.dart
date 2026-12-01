import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/push/unified_push/unified_push_provider.dart';

import '../test/support/fake_notification_server.dart';
import 'support/scenario.dart';
import 'support/test_distributor.dart';
import 'support/unified_push_helper.dart';

void main() {
  scenario(
    'a push shows once whether the helper or the app gets to it, and the '
    'app taking its name back leaves no push to the helper',
    (scenario) async {
      final homeserver = scenario.homeserver;
      final me = await homeserver.register('me');
      final friend = await homeserver.register('friend');
      final lobby = await friend.createRoom('Lobby', invite: [me]);
      await me.join(lobby);

      final server = await LocalPushServer.start(hasGateway: true);
      addTearDown(server.close);
      final distributor = await TestDistributor.start(server);
      addTearDown(distributor.close);

      final app = await scenario.launchApp(
        signedInAs: me,
        settings: {'notifyWhenAppInForeground': true},
      );
      await chooseUnifiedPush(app);
      await app.waitUntil(
        'the distributor giving out an endpoint',
        () => distributor.endpoint != null,
      );
      await waitForPushers(app, me, [
        (distributor.endpoint!, server.gatewayUrl),
      ]);
      final bus = DBusClient.session();
      addTearDown(bus.close);
      final desktop = await FakeNotificationServer.start(bus);
      final dataDir = await AppDataDirectory.resolve();
      await installUnifiedPushHelper(dataDir);

      /// The notifications whose latest line is [text]: the app's show a
      /// room's conversation, the helper's one message.
      int shownOf(String text) => desktop.received
          .where((shown) => shown.body.split('\n').last.endsWith(text))
          .length;

      /// Rust shows a room's messages one after another, so once [text]
      /// shows, so did, or never will, everything sync brought before it.
      Future<void> shown(String text) =>
          app.waitUntil('"$text" showing', () => shownOf(text) == 1);

      // The name is free, as when Meteor quits, while sync goes on: the
      // helper the bus starts for the push and the app's sync both get to
      // the message, and only the first tells of it.
      final provider = UnifiedPushProvider.running.value!;
      await provider.stop();
      final bothId = await friend.sendText(lobby, 'Both see this');
      final both = await pushFor(app, server, lobby, bothId);
      await distributor.deliver(both);
      await app.waitUntil('the helper ending', () => !unifiedPushHelperRuns());
      expect(unifiedPushHelperStarts(), 1);
      await friend.sendText(lobby, 'After the helper');
      await shown('After the helper');
      expect(shownOf('Both see this'), 1);

      // The app takes its name back: what the distributor sends from then
      // on is the app's, which leaves it to sync, and nothing starts the
      // helper, not even the same push again.
      await provider.start();
      await app.waitUntil(
        'the app holding its name again',
        () async => await _ownerProcess(bus) == pid,
      );
      final onlyId = await friend.sendText(lobby, 'Only the app');
      final only = await pushFor(app, server, lobby, onlyId);
      expect(only['notification'], containsPair('event_id', onlyId));
      await distributor.deliver(only);
      await distributor.deliver(both);
      await shown('Only the app');
      await friend.sendText(lobby, 'Last one');
      await shown('Last one');

      expect(unifiedPushHelperRuns(), isFalse);
      // Not started again at any moment, not only not running now.
      expect(unifiedPushHelperStarts(), 1);
      expect(await _ownerProcess(bus), pid);
      expect(shownOf('Both see this'), 1);
      expect(shownOf('Only the app'), 1);
      for (final notification in desktop.received) {
        expect(notification.appName, 'Meteor');
        expect(notification.appIcon, 'cc.lxy.meteor');
        expect(
          notification.hints['desktop-entry'],
          const DBusString('cc.lxy.meteor'),
        );
        expect(notification.hints['category'], const DBusString('im.received'));
      }
    },
    skip: Platform.isLinux ? null : onlyLinuxHasUnifiedPush,
  );
}

/// The process that owns the app's UnifiedPush name, which is the app's own
/// while it uses UnifiedPush: scenarios run in the app.
Future<int?> _ownerProcess(DBusClient bus) async {
  final owner = await bus.getNameOwner('cc.lxy.meteor.UnifiedPush');
  if (owner == null) return null;
  return bus.getConnectionUnixProcessId(owner);
}
