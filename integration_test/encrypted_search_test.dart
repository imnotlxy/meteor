import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/scenario.dart';

/// More than fit on the screen, so that the oldest message only shows by
/// jumping to it.
const _laterMessages = 80;

const _phoneSize = Size(400, 800);

Finder _onSearchPage(Finder finder) =>
    find.descendant(of: find.byType(RoomMessageSearchPage), matching: finder);

Finder _result(String text) =>
    _onSearchPage(find.textContaining(text, findRichText: true));

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  // The actors speak plain HTTP and have no Olm machine, so only the app can
  // send what is really encrypted. Theirs arrive as plain events of the room
  // from before it turned encrypted, which the server could search but must
  // not be asked to.
  scenario('messages of an encrypted room are found on the device', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Observatory', invite: [me]);
    await me.join(room);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Observatory'));

    await friend.sendText(room, '今天晚上的流星雨很好看');
    await friend.sendText(room, 'Perseid shower peaks tonight');
    for (var number = 1; number <= _laterMessages; number++) {
      await friend.sendText(room, 'log entry $number');
    }
    await app.waitFor(_bubble('log entry $_laterMessages'));
    await friend.enableEncryption(room);
    await app.waitUntil(
      'the app to learn that the room is encrypted',
      () async => (await Hub.roomDetails(room)).isEncrypted,
    );

    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      '望远镜的秘密坐标 telescope',
    );
    await app.tap(find.byTooltip('Send message'));
    await app.waitFor(_bubble('望远镜的秘密坐标'));
    final sent = await friend.waitForEvent(
      room,
      (event) => event['type'] == 'm.room.encrypted',
    );
    expect(sent.toString(), isNot(contains('telescope')));

    await app.tap(find.byTooltip('Search messages'));
    final searchField = find.widgetWithText(TextField, 'Search messages');

    await app.enterText(searchField, '秘密');
    await app.waitFor(_result('望远镜的秘密坐标'));
    await app.waitFor(
      _onSearchPage(
        find.text('Only messages decrypted on this device are searched'),
      ),
    );
    expect(_onSearchPage(find.textContaining('Look back')), findsNothing);

    await app.enterText(searchField, 'TELESCOPE');
    await app.waitFor(_result('望远镜的秘密坐标'));

    await app.enterText(searchField, 'perseid');
    await app.waitFor(_result('Perseid shower peaks tonight'));
    await app.shot('results-wide');

    await app.enterText(searchField, 'nothing like this');
    await app.waitFor(_onSearchPage(find.text('No messages found')));
    await app.waitUntil(
      'all of the history to be on the device',
      () => !_onSearchPage(find.text('Search older history')).tryEvaluate(),
    );
    await app.shot('no-results-wide');

    await app.resize(_phoneSize);
    await app.enterText(searchField, 'perseid');
    await app.waitFor(_result('Perseid shower peaks tonight'));
    await app.shot('results-narrow');
    await app.resize(null);

    await app.enterText(searchField, '流星');
    await app.waitFor(_result('今天晚上的流星雨很好看'));

    expect(_bubble('今天晚上的流星雨很好看'), findsNothing);
    await app.tap(_result('今天晚上的流星雨很好看'));
    await app.waitUntil(
      'the search page to close',
      () => !find.byType(RoomMessageSearchPage).tryEvaluate(),
    );
    await app.waitFor(_bubble('今天晚上的流星雨很好看'));

    expect(
      scenario.homeserver.requests.fromApp(
        method: 'POST',
        pathEnding: '/search',
      ),
      isEmpty,
    );
  });
}
