import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

/// In the chat, as opposed to the preview in the room list.
Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

final _timeline = find
    .descendant(
      of: find.byType(ChatRoomPage),
      matching: find.byType(Scrollable),
    )
    .first;

/// Far more than the screen shows, so scrolling up leaves the newest behind.
const _historyLength = 60;

void main() {
  scenario('sending from far up in the history shows the sent message', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Logbook', invite: [me]);
    await me.join(room);
    for (var entry = 1; entry <= _historyLength; entry++) {
      await friend.sendText(room, 'Log entry $entry');
    }

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Logbook'));
    final newest = _bubble('Log entry $_historyLength');
    await app.waitFor(newest.hitTestable());

    // A drag ends where the loaded history does, which grows as it loads.
    final start = find.text('Beginning of room').hitTestable();
    await app.waitUntil('the start of the history to scroll in', () async {
      await app.scrollDown(_timeline, 600);
      return start.tryEvaluate();
    });
    await app.shot('scrolled-up');

    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'Sent from the archive',
    );
    await app.tap(find.byTooltip('Send message'));
    await friend.waitForText(room, 'Sent from the archive');
    await app.waitFor(_bubble('Sent from the archive').hitTestable());
    await app.shot('sent');

    await friend.sendText(room, 'Received');
    await app.waitFor(_bubble('Received').hitTestable());
    await app.shot('own-messages-unnamed');
    expect(
      find.descendant(of: find.byType(ChatRoomPage), matching: find.text('me')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.text('friend'),
      ),
      findsWidgets,
    );
  });
}
