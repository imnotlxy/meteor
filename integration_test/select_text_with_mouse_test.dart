import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

const _text = 'The quick brown fox jumps over the lazy dog';

/// Phones select a message's text in its menu, not in its bubble
/// (`_supportsInlineMessageSelection` in message_text.dart).
final String? _noSelectionInBubbles = Platform.isAndroid || Platform.isIOS
    ? 'phones select message text in the message menu, not in the bubble'
    : null;

void main() {
  scenario('dragging the mouse over a message selects, not replies', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Proofreading', invite: [me]);
    await me.join(room);
    final message = await friend.sendText(room, _text);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Proofreading'));
    final bubble = find.descendant(
      of: find.byType(ChatRoomPage),
      matching: find.textContaining(_text, findRichText: true),
    );

    await app.dragMouse(bubble, const Offset(-120, 0));
    await app.shot('selected');
    expect(find.textContaining('Replying to'), findsNothing);

    await app.secondaryTap(bubble);
    await app.tap(find.text('Reply'));
    await app.waitFor(find.textContaining('Replying to'));
    await app.tap(find.byTooltip('Send message'));

    final reply = await friend.waitForEvent(room, (event) {
      final content = event['content'] as Map<String, Object?>;
      final relation = content['m.relates_to'] as Map<String, Object?>?;
      final inReplyTo = relation?['m.in_reply_to'] as Map<String, Object?>?;
      return inReplyTo?['event_id'] == message;
    });
    final content = reply['content'] as Map<String, Object?>;
    expect(content['formatted_body'], contains('<blockquote>'));
    expect(content['formatted_body'], contains('fox'));
    expect(content['formatted_body'], isNot(contains(_text)));
  }, skip: _noSelectionInBubbles);
}
