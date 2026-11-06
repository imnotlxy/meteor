import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/message_search.dart';

import 'actor.dart';
import 'logging_proxy.dart';
import 'meteor_app.dart';
import 'scenario.dart';

/// Several pages of the backfill's, so that the message before them is far
/// out of reach of what sync delivers.
const _laterMessages = 250;

const _oldMessage = '英仙座流星雨 Perseid logbook';

const phoneSize = Size(400, 800);

Finder onSearchPage(Finder finder) =>
    find.descendant(of: find.byType(RoomMessageSearchPage), matching: finder);

/// A room encrypted before the app ever ran, whose oldest message is only on
/// the server. The actors have no Olm machine, so the history is plain events
/// of a room the server must not be asked to search.
Future<void> roomWithHistory(Scenario scenario, Actor me, String name) async {
  final friend = await scenario.homeserver.register('friend');
  final room = await friend.createRoom(name, invite: [me]);
  await me.join(room);
  await friend.sendText(room, _oldMessage);
  for (var number = 1; number <= _laterMessages; number++) {
    await friend.sendText(room, 'log entry $number');
  }
  await friend.enableEncryption(room);
}

/// Keeps the app from getting any history. It gives up on a request after a
/// while, and searching makes it ask again.
HeldRequests holdHistory(Scenario scenario) =>
    scenario.homeserver.requests.hold(
      (request) => request.actor == null && request.path.endsWith('/messages'),
    );

Future<void> openSearch(
  MeteorApp app, {
  required String room,
  required String tooltip,
}) async {
  await app.tap(find.text(room));
  await app.tap(find.byTooltip(tooltip));
}
