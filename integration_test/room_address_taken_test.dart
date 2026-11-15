import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';

import 'support/scenario.dart';

void main() {
  scenario('a taken room address is explained on its field', (scenario) async {
    final other = await scenario.homeserver.register('other');
    final lobby = await other.createRoom(
      'Their lobby',
      aliasLocalPart: 'lobby',
    );
    final me = await scenario.homeserver.register('me');

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(
      find.byTooltip(
        isDesktopPlatform(defaultTargetPlatform)
            ? 'New Chat (${primaryShortcutLabel('N', defaultTargetPlatform)})'
            : 'New Chat',
      ),
    );
    await app.tap(find.text('New Room'));
    await app.enterText(find.widgetWithText(TextField, 'Room Name'), 'Lounge');
    final address = find.widgetWithText(TextField, 'Room Address');
    await app.enterText(address, 'lobby');
    await app.scrollUp(find.text('Who can join'), 500);
    await app.tap(find.text('Create Room'));

    await app.waitFor(find.text('This address is already taken').hitTestable());
    await app.shot('address-taken');

    await app.enterText(address, 'lounge');
    await app.scrollUp(find.text('Who can join'), 500);
    await app.tap(find.text('Create Room'));
    await app.waitFor(find.byType(ChatRoomPage));
    await app.waitUntil('the form to close', () => address.evaluate().isEmpty);

    final lounge = await me.roomOfAlias('#lounge:localhost');
    expect(await me.roomName(lounge), 'Lounge');
    expect(await me.roomOfAlias('#lobby:localhost'), lobby);
  });
}
