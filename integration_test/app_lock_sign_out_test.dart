import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show FilledButton;
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';

import 'support/scenario.dart';

void main() {
  scenario('three wrong PINs sign every account out of a locked app', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final other = await scenario.homeserver.register('other');
    await me.createRoom('Rocket lab');
    scenario.homeserver.hideOAuth();
    final myDevicesBefore = await me.deviceIds();
    final otherDevicesBefore = await other.deviceIds();

    final app = await scenario.launchApp(
      signedInAs: me,
      alsoSignedIn: [other],
      appLockPin: '2580',
    );
    await app.waitFor(find.text('Enter your PIN'));
    final myAppDevices = (await me.deviceIds()).difference(myDevicesBefore);
    final otherAppDevices = (await other.deviceIds()).difference(
      otherDevicesBefore,
    );
    expect(myAppDevices, hasLength(1));
    expect(otherAppDevices, hasLength(1));
    await app.waitUntil(
      'the locked app to sync',
      () => scenario.homeserver.requests
          .fromApp(pathEnding: '/sync')
          .any((request) => request.status == 200),
    );
    expect(find.text('Rocket lab'), findsNothing);

    await app.enterPin('1111');
    await app.waitFor(find.text('Wrong PIN. 2 attempts left.'));
    await app.enterPin('2222');
    await app.waitFor(find.text('Wrong PIN. 1 attempt left.'));
    await app.enterPin('3333');

    await app.waitFor(find.widgetWithText(FilledButton, 'Continue'));
    expect(find.text('Enter your PIN'), findsNothing);
    expect(await me.deviceIds(), isNot(contains(myAppDevices.single)));
    expect(await other.deviceIds(), isNot(contains(otherAppDevices.single)));
    final dataDir = await AppDataDirectory.resolve();
    expect(File('$dataDir/${AppLockStore.fileName}').existsSync(), isFalse);
  });
}
