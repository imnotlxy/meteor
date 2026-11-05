import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/scenario.dart';

void main() {
  scenario('an account with a damaged state store comes back from the server', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final other = await scenario.homeserver.register('other');
    await me.createRoom('Rocket lab');
    final room = await other.createRoom('Telescope club');

    final app = await scenario.launchApp(signedInAs: me, alsoSignedIn: [other]);
    await app.waitFor(find.text('Rocket lab'));
    await app.switchTo(other);
    await app.waitFor(find.text('Telescope club'));
    await app.switchTo(me);
    await app.waitFor(find.text('Rocket lab'));

    await app.damageStore(other, 'matrix-sdk-state.sqlite3');
    await app.switchTo(other);

    await app.tap(find.text('Telescope club'));
    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'Still here',
    );
    await app.tap(find.byTooltip('Send message'));
    await other.waitForText(room, 'Still here');
    expect(
      scenario.homeserver.requests.fromApp(
        method: 'POST',
        pathEnding: '/login',
      ),
      isEmpty,
      reason: 'the session survives a rebuilt state store',
    );

    await app.switchTo(me);
    await app.waitFor(find.text('Rocket lab'));

    await app.switchTo(other);
    await app.waitFor(find.text('Telescope club'));
    await other.sendText(room, 'Live after the rebuild');
    await app.waitFor(
      find.textContaining('Live after the rebuild', findRichText: true),
    );
    await app.shot('rebuilt');
  });
}
