import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/push/unified_push/unified_push_provider.dart';

import '../test/support/fake_notification_server.dart';
import 'support/e2e_environment.dart';
import 'support/headless_device.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';
import 'support/test_distributor.dart';

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  scenario(
    'pushes for a closed Meteor show through the helper the bus starts, and '
    'a click opens their room',
    (scenario) async {
      final homeserver = scenario.homeserver;
      final me = await homeserver.register('me');
      final friend = await homeserver.register('friend');
      final friendDevice = await HeadlessDevice.logIn(homeserver.url, friend);
      addTearDown(friendDevice.close);
      final vault = await friend.createRoom('Vault', invite: [me]);
      await friend.enableEncryption(vault);
      await me.join(vault);
      await friendDevice.waitForRoom(vault);

      final server = await LocalPushServer.start(hasGateway: true);
      addTearDown(server.close);
      final distributor = await TestDistributor.start(server);
      addTearDown(distributor.close);

      // The app's own notifications stay out of the server's list.
      final app = await scenario.launchApp(
        signedInAs: me,
        settings: {'notifyWhenAppInForeground': false},
      );
      await chooseUnifiedPush(app);
      await app.waitUntil(
        'the distributor giving out an endpoint',
        () => distributor.endpoint != null,
      );
      await waitForPushers(app, me, [
        (distributor.endpoint!, server.gatewayUrl),
      ]);

      // As when Meteor quits: its name on the bus is free for the helper.
      await UnifiedPushProvider.running.value?.stop();
      final dataDir = await AppDataDirectory.resolve();
      await _installHelper(dataDir);
      final bus = DBusClient.session();
      addTearDown(bus.close);
      final desktop = await FakeNotificationServer.start(bus);

      // The app's sync takes in the key first, so the helper can read it.
      await friendDevice.sendText(vault, 'The code is 0451');
      await app.waitFor(find.textContaining('The code is 0451'));
      final notify = await _pushFor(app, server, vault);
      await distributor.deliver(notify);

      await app.waitUntil(
        'the helper showing the push',
        () => desktop.received.isNotEmpty,
      );
      final shown = desktop.received.single;
      expect(shown.summary, 'Vault');
      expect(shown.body, 'friend: The code is 0451');
      expect(shown.hints['desktop-entry'], const DBusString('cc.lxy.meteor'));
      await app.waitUntil('the helper ending', () => !_helperRuns());

      // What the notification portal does with a click on the helper's
      // notification in the Flatpak (the helper's tests check what it asks
      // the portal for), as the helper has ended.
      final account = _accountOf(notify);
      await bus.callMethod(
        destination: 'cc.lxy.meteor',
        path: DBusObjectPath('/cc/lxy/meteor'),
        interface: 'org.freedesktop.Application',
        name: 'ActivateAction',
        values: [
          const DBusString('open-notification'),
          DBusArray.variant([
            DBusStruct([
              DBusString(account),
              DBusString(vault),
              DBusString(_eventOf(notify)),
            ]),
          ]),
          DBusDict.stringVariant({}),
        ],
        replySignature: DBusSignature(''),
      );

      await app.waitFor(_bubble('The code is 0451'));
    },
    skip: Platform.isLinux ? null : onlyLinuxHasUnifiedPush,
  );
}

/// Has the sandbox's session bus start the helper for calls to the app's
/// name, as the Flatpak's exported service file does. Outside the Flatpak it
/// shows notifications through `org.freedesktop.Notifications`.
Future<void> _installHelper(String dataDir) async {
  final services = E2eEnvironment.busServices;
  await services.create(recursive: true);
  await File('${services.path}/cc.lxy.meteor.UnifiedPush.service')
      .writeAsString(
        '[D-BUS Service]\n'
        'Name=cc.lxy.meteor.UnifiedPush\n'
        'Exec=${E2eEnvironment.unifiedPushHelper} --data-dir $dataDir\n',
      );
  final bus = DBusClient.session();
  try {
    await bus.callMethod(
      destination: 'org.freedesktop.DBus',
      path: DBusObjectPath('/org/freedesktop/DBus'),
      interface: 'org.freedesktop.DBus',
      name: 'ReloadConfig',
      replySignature: DBusSignature(''),
    );
  } finally {
    await bus.close();
  }
}

/// The homeserver's push of the latest event in [roomId], once the gateway
/// took it in.
Future<Map<String, Object?>> _pushFor(
  MeteorApp app,
  LocalPushServer server,
  String roomId,
) async {
  bool inRoom(Map<String, Object?> body) => switch (body) {
    {'notification': {'room_id': final String room}} => room == roomId,
    _ => false,
  };
  await app.waitUntil(
    'the homeserver pushing the message',
    () => server.notifies.any(inRoom),
  );
  return server.notifies.lastWhere(inRoom);
}

String _accountOf(Map<String, Object?> notify) => switch (notify) {
  {
    'notification': {
      'devices': [
        {'data': {'default_payload': {'meteor_account': final String account}}},
        ...,
      ],
    },
  } =>
    account,
  _ => throw StateError('the push names no account: $notify'),
};

String _eventOf(Map<String, Object?> notify) => switch (notify) {
  {'notification': {'event_id': final String event}} => event,
  _ => throw StateError('the push names no event: $notify'),
};

bool _helperRuns() {
  final helper = E2eEnvironment.unifiedPushHelper;
  for (final entry in Directory('/proc').listSync()) {
    final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (int.tryParse(name) == null) continue;
    try {
      final cmdline = File('${entry.path}/cmdline').readAsStringSync();
      if (cmdline.split('\u0000').contains(helper)) return true;
    } on FileSystemException {
      continue;
    }
  }
  return false;
}
