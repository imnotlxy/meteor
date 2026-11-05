import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/scenario.dart';

void main() {
  scenario('an account with a damaged crypto store waits for a new login', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final other = await scenario.homeserver.register('other');
    scenario.homeserver.hideOAuth();
    await me.createRoom('Rocket lab');
    final room = await other.createRoom('Telescope club');

    final app = await scenario.launchApp(signedInAs: me, alsoSignedIn: [other]);
    await app.waitFor(find.text('Rocket lab'));
    await app.switchTo(other);
    await app.waitFor(find.text('Telescope club'));
    await app.switchTo(me);
    await app.waitFor(find.text('Rocket lab'));

    await app.damageStore(other, 'matrix-sdk-crypto.sqlite3');
    await app.switchTo(other);

    await app.waitFor(find.text('Sign in again as ${other.userId}'));
    await app.tap(find.byTooltip('Back'));
    await app.waitFor(find.text('Rocket lab'));
    await app.tap(find.byTooltip('Switch account'));
    await app.waitFor(find.text('Needs to sign in again'));
    await app.shot('switcher');

    await app.tap(find.widgetWithText(ListTile, other.userId).first);
    await app.waitFor(find.text('Sign in again as ${other.userId}'));
    await app.shot('sign-in-again');

    final server = app.widget<TextFormField>(
      find.widgetWithText(TextFormField, 'Server Name or URL'),
    );
    expect(server.controller?.text, '${scenario.homeserver.url}/');
    expect(server.enabled, isFalse);

    await app.tap(find.text('Continue'));
    final username = find.widgetWithText(TextFormField, 'Username');
    final password = find.widgetWithText(TextFormField, 'Password');
    await app.waitFor(username);
    expect(
      app.widget<TextFormField>(username).controller?.text,
      other.localpart,
    );

    await app.enterText(username, me.userId);
    await app.enterText(password, me.password);
    await app.tap(find.widgetWithText(FilledButton, 'Sign In'));
    await app.waitFor(
      find.text(
        "This is a different account. "
        'Sign in as ${other.userId}.',
      ),
    );
    await app.shot('wrong-account');

    await app.enterText(username, other.userId);
    await app.enterText(password, other.password);
    await app.tap(find.widgetWithText(FilledButton, 'Sign In'));

    await app.tap(find.text('Telescope club'));
    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'Back again',
    );
    await app.tap(find.byTooltip('Send message'));
    await other.waitForText(room, 'Back again');

    await app.tap(find.byTooltip('Switch account'));
    await app.waitFor(find.widgetWithText(ListTile, me.userId).first);
    expect(find.text('Needs to sign in again'), findsNothing);
  });
}
