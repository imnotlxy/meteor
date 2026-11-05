import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

import 'support/scenario.dart';

Finder _tile(String text) => find.descendant(
  of: find.byType(RoomTile),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  scenario('rooms are labelled without repeating or exposing ids', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    final friend = await homeserver.register('friend');

    final direct = await friend.createRoom('', invite: [me], isDirect: true);
    await me.join(direct);
    await me.setAccountData('m.direct', {
      friend.userId: [direct],
    });
    await friend.sendText(direct, 'Tea at four?');

    final group = await friend.createRoom(
      'Pilot boat',
      invite: [me],
      aliasLocalPart: 'pilot-boat',
    );
    await me.join(group);
    await friend.sendText(group, 'Boat leaves at dawn');

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(_tile('Tea at four?'));
    await app.waitFor(_tile('Boat leaves at dawn'));
    await app.shot('room-list');

    expect(
      find.descendant(
        of: find.byType(RoomTile),
        matching: find.text('Tea at four?', findRichText: true),
      ),
      findsOneWidget,
    );
    expect(_tile(': Boat leaves at dawn'), findsOneWidget);

    await app.tap(find.text('Pilot boat'));
    await app.tap(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.text('Pilot boat'),
      ),
    );
    await app.waitFor(find.byType(RoomDetailsPage));
    await app.waitFor(find.text('#pilot-boat:localhost'));
    await app.shot('room-details');
    expect(find.text(group), findsNothing);
  });
}
