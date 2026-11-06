import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_search.dart';

import 'support/scenario.dart';
import 'support/search_backfill.dart';

Finder _result(String text) =>
    onSearchPage(find.textContaining(text, findRichText: true));

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  scenario('a message this device never downloaded is found', (scenario) async {
    final me = await scenario.homeserver.register('me');
    await roomWithHistory(scenario, me, 'Observatory');
    final history = holdHistory(scenario);

    final app = await scenario.launchApp(signedInAs: me);
    await openSearch(app, room: 'Observatory', tooltip: 'Search messages');
    final searchField = find.widgetWithText(TextField, 'Search messages');
    await app.enterText(searchField, 'Perseid');
    await app.waitFor(
      onSearchPage(find.textContaining('fetching older messages')),
    );
    expect(_result('Perseid logbook'), findsNothing);
    await app.shot('backfilling-wide');
    await app.resize(phoneSize);
    await app.settle();
    await app.shot('backfilling-narrow');
    await app.resize(null);

    history.release();
    await app.waitFor(
      onSearchPage(
        find.text('Only messages decrypted on this device are searched'),
      ),
    );
    await app.enterText(searchField, '');
    await app.enterText(searchField, 'Perseid');
    await app.waitFor(_result('Perseid logbook'));
    expect(onSearchPage(find.text('Search older history')), findsNothing);
    await app.shot('found-wide');

    await app.tap(_result('Perseid logbook'));
    await app.waitUntil(
      'the search page to close',
      () => !find.byType(RoomMessageSearchPage).tryEvaluate(),
    );
    await app.waitFor(_bubble('Perseid logbook'));

    expect(
      scenario.homeserver.requests.fromApp(
        method: 'POST',
        pathEnding: '/search',
      ),
      isEmpty,
    );
  });
}
