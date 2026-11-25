import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

import 'support/scenario.dart';

Finder _inRoomList(String text) => find.descendant(
  of: find.byType(RoomTile),
  matching: find.textContaining(text, findRichText: true),
);

Finder _inChat(String text) =>
    find.descendant(of: find.byType(ChatRoomPage), matching: find.text(text));

void main() {
  // The homeserver of the scenarios takes `$LAZY` for a state key, so the
  // rooms connection brings no member event with a room's latest message.
  scenario('who wrote last is named in the room list before the room is '
      'opened, and a new name reaches both the list and the open chat', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    await friend.setDisplayName('Garden Keeper');
    final room = await friend.createRoom('Garden club', invite: [me]);
    await me.join(room);
    await friend.sendText(room, 'The tulips are up');

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(_inRoomList('Garden Keeper: The tulips are up'));
    await app.settle();
    await app.shot('named-before-opening');

    await app.tap(find.text('Garden club'));
    await app.waitFor(_inChat('Garden Keeper'));

    await friend.setDisplayName('Seed Keeper');
    await friend.sendText(room, 'Seeds are in the shed');
    await app.waitFor(_inChat('Seed Keeper'));
    await app.waitFor(_inRoomList('Seed Keeper: Seeds are in the shed'));
    expect(_inChat('Garden Keeper'), findsNothing);
    await app.settle();
    await app.shot('renamed-while-open');
  });
}
