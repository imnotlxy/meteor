import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

const _text = 'Low tide at six';

/// From the text out into the padding of its bubble: on the text itself a
/// double tap selects a word on desktop.
const _intoPadding = Offset(-7, -5);

final _messageText = find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(_text, findRichText: true),
);

final _thumbsUpChip = find.ancestor(
  of: find.descendant(
    of: find.byType(ChatRoomPage),
    matching: find.textContaining('👍', findRichText: true),
  ),
  matching: find.byType(InkWell),
);

Map<String, Object?> _contentOf(Map<String, Object?> event) =>
    event['content'] as Map<String, Object?>;

void main() {
  scenario('tapping a message twice reacts to it, and twice again takes the '
      'reaction back', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Harbour', invite: [me]);
    await me.join(room);
    final message = await friend.sendText(room, _text);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Harbour'));
    await app.waitFor(_messageText.hitTestable());
    Offset besideText() => app.rectOf(_messageText).topLeft + _intoPadding;

    await app.doubleTapAt(besideText());
    final reaction = await friend.waitForEvent(room, (event) {
      final relation = _contentOf(event)['m.relates_to'];
      return event['type'] == 'm.reaction' &&
          relation is Map<String, Object?> &&
          relation['event_id'] == message &&
          relation['key'] == '👍';
    });
    // The chip takes no tap, and the bubble no second reaction, until the
    // room has the reaction from the server.
    await app.waitUntil(
      'the reaction to be sent',
      () =>
          _thumbsUpChip.tryEvaluate() &&
          app.widget<InkWell>(_thumbsUpChip.first).onTap != null,
    );
    await app.shot('reacted');

    await app.doubleTapAt(besideText());
    await friend.waitForEvent(
      room,
      (event) =>
          event['type'] == 'm.room.redaction' &&
          (event['redacts'] ?? _contentOf(event)['redacts']) ==
              reaction['event_id'],
    );
    await app.waitUntil(
      'the reaction to be gone',
      () => !_thumbsUpChip.tryEvaluate(),
    );
    await app.shot('taken back');
  });
}
