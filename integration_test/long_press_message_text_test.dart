import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

void main() {
  scenario('a finger held on message text opens the message menu', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Tablet', invite: [me]);
    await me.join(room);
    final message = await friend.sendText(room, 'Hold this line');

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Tablet'));
    final finger = await app.press(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.textContaining('Hold this line', findRichText: true),
      ),
    );
    await app.waitFor(find.text('Reply'));
    await app.release(finger);
    await app.shot('menu');

    await app.tap(find.text('Reply'));
    await app.waitFor(find.textContaining('Replying to'));
    await app.enterText(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.byType(TextField),
      ),
      'Got it',
    );
    await app.tap(find.byTooltip('Send message'));

    await friend.waitForEvent(room, (event) {
      final content = event['content'] as Map<String, Object?>;
      final relation = content['m.relates_to'] as Map<String, Object?>?;
      final inReplyTo = relation?['m.in_reply_to'] as Map<String, Object?>?;
      return inReplyTo?['event_id'] == message;
    });
  });
}
