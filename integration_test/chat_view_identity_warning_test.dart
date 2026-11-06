import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/headless_device.dart';
import 'support/scenario.dart';

void main() {
  // Only a contact with real keys can change identity, and the warning takes
  // the whole way from their new keys through sync to the banner.
  scenario('a contact resetting their identity warns until accepted', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final device = await HeadlessDevice.logIn(scenario.homeserver.url, friend);
    addTearDown(device.close);
    final room = await friend.createRoom('Sealed room', invite: [me]);
    await friend.enableEncryption(room);
    await me.join(room);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Sealed room'));
    await app.waitUntil(
      'the app to learn that the room is encrypted',
      () async => (await Hub.roomDetails(room)).isEncrypted,
    );
    // Encrypting takes the keys of every member, so the app now knows the
    // identity that is about to change.
    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'Sealed with the old keys',
    );
    await app.tap(find.byTooltip('Send message'));
    await friend.waitForEvent(
      room,
      (event) => event['type'] == 'm.room.encrypted',
    );

    await device.resetIdentity(friend.password);

    final warning = find.textContaining('identity has changed');
    await app.waitFor(warning);
    await app.shot('identity-warning');

    await app.tap(find.text('Got it'));
    await app.waitUntil('the warning to go', () => warning.evaluate().isEmpty);
  });
}
