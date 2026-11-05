import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_details_page.dart';

import 'support/actor.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';
import 'support/test_homeserver.dart';

/// In the chat, as opposed to the preview in the room list.
Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

/// A message that came in under a page covering the room.
Finder _coveredBubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage, skipOffstage: false),
  matching: find.textContaining(text, findRichText: true, skipOffstage: false),
  skipOffstage: false,
);

final _timeline = find
    .descendant(
      of: find.byType(ChatRoomPage),
      matching: find.byType(Scrollable),
    )
    .first;

Finder _newMessagesBadge(int count) =>
    find.descendant(of: find.byType(Badge), matching: find.text('$count'));

/// Everything the app asked the server to mark as read so far, in order, as
/// `<receipt type> <event id>`.
List<String> _readLog(TestHomeserver homeserver) => [
  for (final request in homeserver.requests.fromApp(method: 'POST'))
    if (request.path.endsWith('/read_markers'))
      'read_markers'
    else if (RegExp(r'/receipt/([^/]+)/([^/]+)$').firstMatch(request.path)
        case final receipt?)
      '${receipt[1]} ${Uri.decodeComponent(receipt[2]!)}',
];

/// Both of what reading up to [eventId] sends, in the order the hub does.
List<String> _readUpTo(String eventId) => [
  'm.fully_read $eventId',
  'm.read $eventId',
];

/// Waits for the server to have answered the read receipt on [eventId], the
/// last thing the hub sends for it, then checks the marker it moved first.
Future<void> _expectReadUpTo(
  MeteorApp app,
  TestHomeserver homeserver,
  Actor reader,
  String room,
  String eventId,
) async {
  await app.waitUntil(
    'the read receipt on $eventId',
    () => homeserver.requests
        .fromApp(method: 'POST', pathEnding: '/receipt/m.read/$eventId')
        .any((request) => request.status == 200),
  );
  expect(await reader.readMarker(room), eventId);
}

void main() {
  scenario('messages count as read once the user can see them', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    final friend = await homeserver.register('friend');
    final room = await friend.createRoom('Night shift', invite: [me]);
    await me.join(room);
    for (var i = 0; i < 40; i++) {
      await friend.sendText(room, 'Log entry $i');
    }

    // Messages arrive here while the window has no focus, and the session has
    // no notification daemon to show them. Not needed once showing a
    // notification copes with that.
    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'notificationsEnabled': false},
    );
    await app.tap(find.text('Night shift'));
    await app.waitFor(_bubble('Log entry 39'));
    final read = await friend.sendText(room, 'Read right away');
    await app.waitFor(_bubble('Read right away'));
    await _expectReadUpTo(app, homeserver, me, room, read);
    final readLogStart = _readLog(homeserver).length;

    await app.scrollDown(_timeline, 500);
    await app.waitFor(_bubble('Log entry 29'));
    await friend.sendText(room, 'Arrived below the viewport');
    await app.waitFor(_newMessagesBadge(1));
    final newestBelow = await friend.sendText(room, 'Also below the viewport');
    await app.waitFor(_newMessagesBadge(2));
    await app.shot('scrolled-up');
    expect(_readLog(homeserver).skip(readLogStart), isEmpty);
    expect(await me.readMarker(room), read);

    await app.scrollUp(_timeline, 2000);
    await _expectReadUpTo(app, homeserver, me, room, newestBelow);
    final readLogBeforeLeaving = _readLog(homeserver).length;

    await app.loseWindowFocus();
    await friend.sendText(room, 'Arrived while away');
    await app.waitFor(_bubble('Arrived while away'));
    final newestWhileAway = await friend.sendText(room, 'Still away');
    await app.waitFor(_bubble('Still away'));
    await app.shot('window-unfocused');
    expect(_readLog(homeserver).skip(readLogBeforeLeaving), isEmpty);
    expect(await me.readMarker(room), newestBelow);

    await app.regainWindowFocus();
    await _expectReadUpTo(app, homeserver, me, room, newestWhileAway);
    final readLogBeforeCovering = _readLog(homeserver).length;

    await app.tap(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.text('Night shift'),
      ),
    );
    await app.waitFor(find.byType(RoomDetailsPage));
    await friend.sendText(room, 'Arrived under the details');
    await app.waitFor(_coveredBubble('Arrived under the details'));
    final newestCovered = await friend.sendText(room, 'Still covered');
    await app.waitFor(_coveredBubble('Still covered'));
    expect(_readLog(homeserver).skip(readLogBeforeCovering), isEmpty);
    expect(await me.readMarker(room), newestWhileAway);

    await app.tap(find.byTooltip('Back').last);
    await _expectReadUpTo(app, homeserver, me, room, newestCovered);

    // Checked last, so that a report held back past the moments above still
    // shows: nothing but the messages the user came back to was ever sent.
    expect(_readLog(homeserver).skip(readLogStart), [
      ..._readUpTo(newestBelow),
      ..._readUpTo(newestWhileAway),
      ..._readUpTo(newestCovered),
    ]);
  });
}
