import 'package:flutter/widgets.dart' show Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart'
    show FilledButton, TextField, TextFormField, ThemeMode;
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/scenario.dart';

const _narrow = Size(400, 720);

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  // The actors speak plain HTTP and have no Olm machine, so only the app can
  // send what is really encrypted, and with no backup and no other device of
  // the user, the store of the session that ended holds the only key to it.
  scenario('an account whose session the server ended waits for a sign-in', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    final roomId = await me.createRoom('Rocket lab');
    await me.enableEncryption(roomId);
    homeserver.hideOAuth();

    final app = await scenario.launchApp();
    await app.logInWithPassword(homeserver.url, me);
    await app.tap(find.text('Rocket lab'));
    await app.waitUntil(
      'the app to learn that the room is encrypted',
      () async => (await Hub.roomDetails(roomId)).isEncrypted,
    );
    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'launch window moves to Friday',
    );
    await app.tap(find.byTooltip('Send message'));
    await app.waitFor(_bubble('launch window moves to Friday'));
    final sent = await me.waitForEvent(
      roomId,
      (event) => event['type'] == 'm.room.encrypted',
    );
    expect(sent.toString(), isNot(contains('Friday')));
    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'fuel numbers still missing',
    );
    await app.waitFor(find.textContaining('Draft: ', findRichText: true));
    // What the debounce still holds back when the session ends is only in
    // memory, and only Dart can tell where it belongs.
    ComposerDraftRegistry.instance.debounce = const Duration(days: 1);
    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'fuel numbers still missing, tanks at 80%',
    );

    final appDevice = (await me.deviceIds()).difference({me.deviceId}).single;
    await me.signOutDevice(appDevice);
    // Wakes the sync under way, whose next request the server turns down.
    await me.sendText(roomId, 'Anyone there?');

    await app.waitFor(find.text('Needs to sign in again'));
    await app.settle();
    await app.shot('waiting-wide');
    await app.resize(_narrow);
    await app.shot('waiting-narrow');
    await app.settings.setThemeMode(ThemeMode.dark);
    await app.settle();
    await app.shot('waiting-narrow-dark');
    await app.resize(null);
    await app.shot('waiting-wide-dark');
    await app.settings.setThemeMode(ThemeMode.light);
    await app.settle();

    await app.tap(find.text('Needs to sign in again'));
    // The login page the account waits on stays beneath this one.
    await app.tap(find.text('Continue').last);
    await app.enterText(
      find.widgetWithText(TextFormField, 'Password'),
      me.password,
    );
    await app.tap(find.widgetWithText(FilledButton, 'Sign In'));
    await app.waitFor(find.text('Rocket lab'));
    await app.waitFor(find.textContaining('tanks at 80%', findRichText: true));
    ComposerDraftRegistry.instance.debounce = const Duration(milliseconds: 500);

    await app.tap(find.text('Rocket lab'));
    await app.waitFor(_bubble('launch window moves to Friday'));

    final logins = homeserver.requests.fromApp(
      method: 'POST',
      pathEnding: '/login',
    );
    expect(logins.map((login) => login.status), [200, 200]);
    expect(find.text('Needs to sign in again'), findsNothing);
  });
}
