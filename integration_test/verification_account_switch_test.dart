import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/widgets/verification_flows_dialog.dart';

import 'support/headless_device.dart';
import 'support/scenario.dart';

void main() {
  scenario('switching to another account cancels the verification under '
      'way, and nothing of it shows there', (scenario) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    final other = await homeserver.register('other');
    await other.createRoom('Observatory');
    final otherDevice = await HeadlessDevice.logIn(homeserver.url, me);
    addTearDown(otherDevice.close);

    final app = await scenario.launchApp(signedInAs: me, alsoSignedIn: [other]);
    await otherDevice.waitForOtherDevice();
    await otherDevice.requestVerification();
    await app.tap(find.text('Accept').hitTestable());
    await app.waitFor(find.text('They Match'));

    // The dialog covers the account switcher, so this stands for what
    // switches while it shows: a notification or a link of the other
    // account, or a shortcut, which all switch the way the switcher does.
    await AccountsStore.instance.refresh();
    final account = AccountsStore.instance.value.firstWhere(
      (account) => account.userId == other.userId,
    );
    await switchToAccount(account.id);
    await app.waitFor(find.text('Observatory'));

    await app.waitUntil(
      'the other device to hear the verification was cancelled',
      () => otherDevice.cancellation != null,
    );
    expect(otherDevice.cancellation, containsPair('code', 'user'));
    expect(otherDevice.cancellation, containsPair('cancelledByUs', false));
    await app.settle();
    expect(find.byType(VerificationFlowsDialog), findsNothing);
    expect(find.text('They Match'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    await app.shot('after-the-switch');
  });
}
