import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

/// In the chat, as opposed to the preview in the room list.
Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  scenario('two users exchange messages', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Launch window', invite: [me]);
    await me.join(room);
    await friend.sendText(room, 'Countdown starts soon');

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Launch window'));
    await app.waitFor(_bubble('Countdown starts soon'));

    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'Ready on my side',
    );
    await app.tap(find.byTooltip('Send message'));
    await app.waitFor(_bubble('Ready on my side'));
    await friend.waitForText(room, 'Ready on my side');

    await friend.sendText(room, 'Copy that, ignition');
    await app.waitFor(_bubble('Copy that, ignition'));
    await app.shot('conversation');
  });
}
