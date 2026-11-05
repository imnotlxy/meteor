import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/scenario.dart';

/// More than one page of results, so that the server hands out a cursor.
const _matchingMessages = 40;

Finder _onSearchPage(Finder finder) =>
    find.descendant(of: find.byType(RoomMessageSearchPage), matching: finder);

Finder _result(String text) =>
    _onSearchPage(find.textContaining(text, findRichText: true));

void main() {
  scenario('a search moves to the device when the room turns encrypted', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Observatory', invite: [me]);
    await me.join(room);
    for (var number = 1; number <= _matchingMessages; number++) {
      await friend.sendText(room, 'comet sighting $number');
    }

    final app = await scenario.launchApp(signedInAs: me);
    final searchField = find.widgetWithText(TextField, 'Search messages');
    final searchesOnDevice = _onSearchPage(
      find.text('Only messages decrypted on this device are searched'),
    );
    List<Object> serverSearches() => scenario.homeserver.requests.fromApp(
      method: 'POST',
      pathEnding: '/search',
    );

    await app.tap(find.text('Observatory'));
    await app.tap(find.byTooltip('Search messages'));
    await app.enterText(searchField, 'comet');
    await app.waitFor(_result('comet sighting $_matchingMessages'));
    expect(serverSearches(), hasLength(1));
    expect(searchesOnDevice, findsNothing);
    await app.shot('server-results');

    await friend.enableEncryption(room);
    await app.waitUntil(
      'the app to learn that the room is encrypted',
      () async => (await Hub.roomDetails(room)).isEncrypted,
    );

    await app.scrollUp(_onSearchPage(find.byType(ListView)), 5000);
    await app.waitUntil(
      'the search to end up on the device or back on the server',
      () => searchesOnDevice.tryEvaluate() || serverSearches().length > 1,
    );
    expect(serverSearches(), hasLength(1));
    await app.waitFor(_result('comet sighting $_matchingMessages'));
    await app.shot('device-results');

    await app.enterText(searchField, 'sighting 7');
    await app.waitFor(_result('comet sighting 7'));
    expect(serverSearches(), hasLength(1));
  });
}
