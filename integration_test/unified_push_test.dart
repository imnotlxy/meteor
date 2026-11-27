import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';
import 'support/test_distributor.dart';

void main() {
  scenario('registers the endpoint of a UnifiedPush distributor as a pusher', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Launch window', invite: [me]);
    await me.join(room);
    final server = await LocalPushServer.start(hasGateway: true);
    addTearDown(server.close);
    final distributor = await TestDistributor.start(server);
    addTearDown(distributor.close);

    final app = await scenario.launchApp(signedInAs: me);
    await chooseUnifiedPush(
      app,
      beforeChoosing: () => _shootThemes(app, 'push-service'),
    );
    await app.waitFor(find.text('Notifications come through e2e.'));

    final first = distributor.endpoint!;
    await waitForPushers(app, me, [(first, server.gatewayUrl)]);
    await app.reveal(find.text('Push service'));
    await _shootThemes(app, 'unifiedpush-registered');

    final event = await friend.sendText(room, 'Countdown starts');
    await app.waitUntil(
      'the homeserver pushing the message to the gateway',
      () => server.notifies.any(
        (body) => switch (body) {
          {
            'notification': {
              'event_id': final String id,
              'devices': [{'pushkey': final String key}, ...],
            },
          } =>
            id == event && key == first,
          _ => false,
        },
      ),
    );

    await distributor.changeEndpoint();
    final second = distributor.endpoint!;
    expect(second, isNot(first));
    await waitForPushers(app, me, [(second, server.gatewayUrl)]);

    await distributor.endRegistration();
    await waitForPushers(app, me, []);
    await app.waitFor(
      find.text(
        "The distributor ended Meteor's registration. Choose a distributor "
        'to receive notifications again.',
      ),
    );
  }, skip: Platform.isLinux ? null : onlyLinuxHasUnifiedPush);
}

Future<void> _shootThemes(MeteorApp app, String name) async {
  await app.settings.setThemeMode(ThemeMode.light);
  await app.settle();
  await app.shot('$name-light');
  await app.settings.setThemeMode(ThemeMode.dark);
  await app.settle();
  await app.shot('$name-dark');
  await app.settings.setThemeMode(ThemeMode.light);
  await app.settle();
}
