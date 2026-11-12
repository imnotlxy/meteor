import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/global_search_page.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/scenario.dart';

/// More than fit on the screen, so that the older message only shows by
/// jumping to it.
const _laterMessages = 60;

Finder _onSearchPage(Finder finder) =>
    find.descendant(of: find.byType(GlobalSearchPage), matching: finder);

Finder _result(String text) =>
    _onSearchPage(find.textContaining(text, findRichText: true));

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

double _top(Finder finder) =>
    (finder.evaluate().single.renderObject! as RenderBox)
        .localToGlobal(Offset.zero)
        .dy;

void main() {
  // The actors speak plain HTTP and have no Olm machine, so only the app can
  // send what is really encrypted.
  scenario('one search finds the messages of all rooms and leads to them', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final harbour = await friend.createRoom('Harbour', invite: [me]);
    final observatory = await friend.createRoom('Observatory', invite: [me]);
    await me.join(harbour);
    await me.join(observatory);
    await friend.sendText(harbour, 'a comet stood over the harbour');
    for (var number = 1; number <= _laterMessages; number++) {
      await friend.sendText(harbour, 'tide table $number');
    }
    await friend.enableEncryption(observatory);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Observatory'));
    await app.waitUntil(
      'the app to learn that the room is encrypted',
      () async => (await Hub.roomDetails(observatory)).isEncrypted,
    );
    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'comet notes for tonight',
    );
    await app.tap(find.byTooltip('Send message'));
    await app.waitFor(_bubble('comet notes for tonight'));
    final sent = await friend.waitForEvent(
      observatory,
      (event) => event['type'] == 'm.room.encrypted',
    );
    expect(sent.toString(), isNot(contains('comet')));

    final entry = find.text('Search messages for “comet”');
    await app.enterText(
      find.widgetWithText(TextField, 'Search rooms'),
      'comet',
    );
    await app.waitFor(entry);
    await app.shot('entry');
    await app.tap(entry);

    final encryptedResult = _result('comet notes for tonight');
    final clearResult = _result('a comet stood over the harbour');
    await app.waitFor(encryptedResult);
    await app.waitFor(clearResult);
    expect(_onSearchPage(find.text('Observatory')), findsOneWidget);
    expect(_onSearchPage(find.text('Harbour')), findsOneWidget);
    expect(
      _top(encryptedResult),
      lessThan(_top(clearResult)),
      reason: 'the newest result comes first',
    );
    // While the page slides in, the screen shows a picture of it from when
    // it was still searching.
    await app.waitUntil(
      'the search page to have come in',
      () =>
          ModalRoute.of(find.byType(GlobalSearchPage).evaluate().single)!
              .animation!
              .isCompleted,
    );
    await app.shot('results');

    final searches = scenario.homeserver.requests.fromApp(
      method: 'POST',
      pathEnding: '/search',
    );
    expect(searches, isNotEmpty);
    expect(searches.first.jsonBody.toString(), isNot(contains('rooms')));

    expect(_bubble('a comet stood over the harbour'), findsNothing);
    await app.tap(clearResult);
    await app.waitUntil(
      'the search page to close',
      () => !find.byType(GlobalSearchPage).tryEvaluate(),
    );
    await app.waitFor(_bubble('a comet stood over the harbour'));
    await app.shot('jumped');

    await app.tap(entry);
    await app.waitFor(encryptedResult);
    await app.tap(encryptedResult);
    await app.waitUntil(
      'the search page to close',
      () => !find.byType(GlobalSearchPage).tryEvaluate(),
    );
    await app.waitFor(_bubble('comet notes for tonight'));
    expect(_bubble('a comet stood over the harbour'), findsNothing);
  });
}
