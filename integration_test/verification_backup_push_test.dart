import 'package:flutter_test/flutter_test.dart';

import 'support/headless_device.dart';
import 'support/scenario.dart';

void main() {
  scenario(
    'a device that accepted a verification gets a new backup by itself',
    (scenario) async {
      final homeserver = scenario.homeserver;
      final me = await homeserver.register('me');
      homeserver.hideOAuth();
      final otherDevice = await HeadlessDevice.logIn(homeserver.url, me);
      addTearDown(otherDevice.close);

      final app = await scenario.launchApp();
      await app.logInWithPassword(homeserver.url, me);
      await otherDevice.waitForOtherDevice();

      await otherDevice.requestVerification();
      await app.tap(find.text('Accept').hitTestable());
      await app.tap(find.text('They Match').hitTestable());
      await app.waitFor(find.text('Your other device is now verified.'));
      await app.tap(find.text('OK').hitTestable());

      await app.tap(find.byTooltip('Settings'));
      await app.tap(find.text('Encryption').hitTestable());
      await app.waitFor(find.text('Enable backup').hitTestable());

      await otherDevice.waitForBackupKeyRequest();
      await otherDevice.createKeyBackup();

      await app.waitFor(find.text('Backup enabled').hitTestable());
      expect(find.text('Enable backup'), findsNothing);
    },
  );
}
