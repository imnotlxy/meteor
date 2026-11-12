import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show SwitchListTile;
import 'package:meteor/services/app_lock/app_lock_controller.dart';

import 'support/scenario.dart';

void main() {
  scenario('the app lock asks for the PIN after time away and keeps syncing', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final roomId = await me.createRoom('Rocket lab', invite: [friend]);
    await friend.join(roomId);

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(find.text('Rocket lab'));

    await app.tap(find.byTooltip('Settings'));
    await app.scrollUp(find.text('Encryption'), 300);
    await app.tap(find.text('App lock'));
    final lockSwitch = find.widgetWithText(
      SwitchListTile,
      'Lock Meteor with a PIN',
    );
    await app.tap(lockSwitch);
    await app.waitFor(find.text('Choose a PIN of 4 digits'));
    await app.enterPin('1234');
    await app.waitFor(
      find.text('This PIN is too easy to guess. Choose another.'),
    );
    await app.enterPin('2580');
    await app.waitFor(find.text('Enter the PIN again'));
    await app.enterPin('2580');
    await app.waitFor(find.text('Change PIN'));
    await app.tap(find.byTooltip('Back'));
    await app.waitUntil(
      'the app lock settings to close',
      () => find.text('Change PIN').evaluate().isEmpty,
    );
    await app.tap(find.byTooltip('Back'));
    await app.waitFor(find.text('Rocket lab').hitTestable());

    await app.leaveFor(
      AppLockController.gracePeriod - const Duration(seconds: 1),
    );
    expect(find.text('Enter your PIN'), findsNothing);
    expect(find.text('Rocket lab').hitTestable(), findsOneWidget);

    await app.leaveFor(AppLockController.gracePeriod);
    await app.waitFor(find.text('Enter your PIN'));
    expect(find.text('Rocket lab'), findsNothing);

    final requests = scenario.homeserver.requests;
    int answeredSyncs() => requests
        .fromApp(pathEnding: '/sync')
        .where((request) => request.status == 200)
        .length;
    final syncsWhenLocked = answeredSyncs();
    await friend.sendText(roomId, 'Sent while locked');
    await app.waitUntil(
      'a sync to bring the message while the app is locked',
      () => answeredSyncs() > syncsWhenLocked,
    );
    expect(find.text('Sent while locked'), findsNothing);

    await app.enterPin('1111');
    await app.waitFor(find.text('Wrong PIN. 2 attempts left.'));
    expect(find.text('Rocket lab'), findsNothing);

    await app.enterPin('2580');
    await app.waitFor(find.text('Rocket lab').hitTestable());
    await app.waitFor(find.textContaining('Sent while locked'));
    expect(find.text('Enter your PIN'), findsNothing);

    await app.tap(find.byTooltip('Settings'));
    await app.scrollUp(find.text('Encryption'), 300);
    await app.tap(find.text('App lock'));
    await app.tap(lockSwitch);
    await app.tap(find.text('Turn off'));
    await app.waitFor(find.text('Enter your current PIN'));
    await app.enterPin('1111');
    await app.waitFor(find.text('Wrong PIN. 2 attempts left.'));
    await app.enterPin('2580');
    await app.waitUntil(
      'the settings to show the lock turned off',
      () =>
          find.text('Enter your current PIN').evaluate().isEmpty &&
          lockSwitch.hitTestable().evaluate().isNotEmpty &&
          find.text('Change PIN').evaluate().isEmpty,
    );
  });
}
