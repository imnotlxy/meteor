import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

const _text = 'Who is bringing the telescope?';

void main() {
  scenario('a sideways trackpad swipe replies, a sloppy scroll does not', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Stargazing', invite: [me]);
    await me.join(room);
    final message = await friend.sendText(room, _text);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Stargazing'));
    final bubble = find.descendant(
      of: find.byType(ChatRoomPage),
      matching: find.textContaining(_text, findRichText: true),
    );
    final replying = find.textContaining('Replying to');

    await app.panTrackpad(bubble, const Offset(-2000, 3000), steps: 2);
    await app.settle();
    expect(replying, findsNothing);

    await app.panTrackpad(bubble, const Offset(-2000, 0));
    await app.waitFor(replying);
    await app.shot('replying');
    await app.enterText(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.byType(TextField),
      ),
      'I am',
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
