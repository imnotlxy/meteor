import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/scenario.dart';

Finder _onSearchPage(Finder finder) =>
    find.descendant(of: find.byType(RoomMessageSearchPage), matching: finder);

void main() {
  scenario(
    'a room the app holds from its start is searched in full once it turns encrypted',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final friend = await scenario.homeserver.register('friend');
      final room = await friend.createRoom('Lighthouse', invite: [me]);
      await me.join(room);
      for (var number = 1; number <= 3; number++) {
        await friend.sendText(room, 'lantern lit $number');
      }

      final app = await scenario.launchApp(signedInAs: me);
      await app.tap(find.text('Lighthouse'));
      await app.waitFor(find.text('Beginning of room'));
      await app.tap(find.byTooltip('Search messages'));

      await friend.enableEncryption(room);
      await app.waitUntil(
        'the app to learn that the room is encrypted',
        () async => (await Hub.roomDetails(room)).isEncrypted,
      );
      await app.enterText(
        find.widgetWithText(TextField, 'Search messages'),
        'lantern',
      );
      await app.waitFor(
        _onSearchPage(
          find.text('Only messages decrypted on this device are searched'),
        ),
      );
      await app.waitFor(
        _onSearchPage(find.textContaining('lantern lit 1', findRichText: true)),
      );

      await app.waitUntil(
        'the search page to learn that the device holds all of the history',
        () => !_onSearchPage(find.text('Search older history')).tryEvaluate(),
      );
      await app.shot('complete-history');
      expect(
        scenario.homeserver.requests.fromApp(
          method: 'POST',
          pathEnding: '/search',
        ),
        isEmpty,
      );
    },
  );
}
