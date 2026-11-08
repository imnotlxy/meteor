import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

import 'support/scenario.dart';

Finder _tile(String name) =>
    find.ancestor(of: find.text(name), matching: find.byType(RoomTile));

void main() {
  scenario('a room of low priority goes to the bottom and pinning it ends '
      'that', (scenario) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    final friend = await homeserver.register('friend');

    final rooms = <String, String>{};
    for (final name in ['Gamma', 'Beta', 'Alpha']) {
      final room = await friend.createRoom(name, invite: [me]);
      await me.join(room);
      await friend.sendText(room, 'News from $name');
      rooms[name] = room;
    }

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(
      find.textContaining('News from Alpha', findRichText: true),
    );
    await app.waitFor(
      find.textContaining('News from Gamma', findRichText: true),
    );

    double top(String name) => app.rectOf(_tile(name)).top;
    Future<void> waitForOrder(List<String> names) =>
        app.waitUntil('the rooms in the order $names', () {
          if (!names.every((name) => _tile(name).tryEvaluate())) {
            return false;
          }
          for (var index = 1; index < names.length; index++) {
            if (top(names[index - 1]) >= top(names[index])) {
              return false;
            }
          }
          return true;
        });
    Future<void> waitForTags(String name, Set<String> tags) => app.waitUntil(
      'the tags $tags on $name',
      () async => setEquals(await me.roomTags(rooms[name]!), tags),
    );

    await waitForOrder(['Alpha', 'Beta', 'Gamma']);

    await app.secondaryTap(_tile('Alpha'));
    await app.tap(find.text('Mark as low priority'));
    await waitForTags('Alpha', {'m.lowpriority'});
    await waitForOrder(['Beta', 'Gamma', 'Alpha']);
    await app.shot('alpha-low-priority');

    await me.tagRoom(rooms['Beta']!, 'm.lowpriority');
    await waitForOrder(['Gamma', 'Alpha', 'Beta']);

    await app.secondaryTap(_tile('Alpha'));
    await app.tap(find.text('Pin'));
    await waitForTags('Alpha', {'m.favourite'});
    await waitForOrder(['Alpha', 'Gamma', 'Beta']);
    await app.shot('alpha-pinned');
  });
}
