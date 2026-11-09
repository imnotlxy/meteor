import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/widgets/settings_group.dart';

import 'support/headless_device.dart';
import 'support/scenario.dart';

const _sessionId = 'session-only-the-backup-could-open';
const _backupUnavailable =
    "Key backup isn't available on this device. Verify it with another "
    'session or enter your recovery key.';
// The detail pane is too short to show the devices row under the backup.
const _belowTheFold = 300.0;
final _encryptionSettings = find.descendant(
  of: find.byType(EncryptionPage),
  matching: find.byType(SettingsListView),
);
const _keysNotInBackup =
    "The keys for some messages aren't in your key backup.";

void main() {
  scenario('a backup created on a verified device opens here by itself', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    homeserver.hideOAuth();
    final room = await me.createRoom('Vault');
    await me.enableEncryption(room);
    await me.sendUndecryptable(room, _sessionId);
    final otherDevice = await HeadlessDevice.logIn(homeserver.url, me);
    addTearDown(otherDevice.close);

    final app = await scenario.launchApp();
    await app.logInWithPassword(homeserver.url, me);
    await otherDevice.waitForOtherDevice();
    await app.tap(find.text('Vault'));
    await app.waitFor(find.text(_backupUnavailable));

    await app.tap(find.byTooltip('Settings'));
    await app.tap(find.text('Encryption').hitTestable());
    await app.waitFor(find.text('1 unverified device'));
    await app.scrollUp(_encryptionSettings, _belowTheFold);
    await app.tap(find.text('Devices').hitTestable());
    await app.tap(find.text('Verify').hitTestable());
    await app.tap(find.text('They Match').hitTestable());
    await app.waitFor(find.text('Your other device is now verified.'));
    await app.tap(find.text('OK').hitTestable());
    await app.tap(find.byTooltip('Back').hitTestable());
    await app.scrollDown(_encryptionSettings, _belowTheFold);
    await app.waitFor(find.text('Enable backup').hitTestable());

    await otherDevice.waitForBackupKeyRequest();
    await otherDevice.createKeyBackup();

    await app.waitFor(find.text('Backup enabled').hitTestable());
    expect(find.text('Enable backup'), findsNothing);
    await app.settle();
    await app.shot('backup-enabled-by-push');

    await app.tap(find.byTooltip('Back').hitTestable());
    await app.waitFor(find.text('Blocked users').hitTestable());
    await app.tap(find.byTooltip('Back').hitTestable());
    await app.waitFor(find.text(_keysNotInBackup).hitTestable());
    expect(find.text(_backupUnavailable), findsNothing);
    expect(
      homeserver.requests.fromApp(method: 'GET', pathEnding: '/$_sessionId'),
      isNotEmpty,
    );
  });
}
