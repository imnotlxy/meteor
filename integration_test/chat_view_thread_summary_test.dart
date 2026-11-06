import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

Finder _inChat(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  scenario('a thread shows under its root and follows new replies', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Workshop', invite: [me]);
    await me.join(room);
    final root = await friend.sendText(room, 'Which lens should we take?');
    await friend.sendText(room, 'The wide one', inThread: root);
    await friend.sendText(room, 'Or the long one', inThread: root);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Workshop'));
    await app.waitFor(_inChat('2 replies'));
    await app.waitFor(_inChat('Or the long one'));

    await friend.sendText(room, 'Both fit in the bag', inThread: root);
    await app.waitFor(_inChat('3 replies'));
    await app.waitFor(_inChat('Both fit in the bag'));
    await app.shot('thread-summary');

    await app.tap(_inChat('3 replies'));
    await app.waitFor(_inChat('The wide one'));
  });
}
