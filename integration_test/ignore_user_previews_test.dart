import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

import 'support/logging_proxy.dart';
import 'support/scenario.dart';

/// The room list stays built under the profile page covering it.
Finder _preview(String text) => find.descendant(
  of: find.byType(RoomTile, skipOffstage: false),
  matching: find.textContaining(text, findRichText: true, skipOffstage: false),
  skipOffstage: false,
);

Finder _profileButtonOf(String userId) => find.byWidgetPredicate(
  (widget) =>
      widget is Semantics && widget.properties.label == 'Open $userId profile',
);

/// Counts the frames on which none of [texts] is in the room list, as a blank
/// can be over before any check made now and then would see it.
class _PreviewWatch {
  _PreviewWatch(List<String> texts) {
    SchedulerBinding.instance.addPersistentFrameCallback((_) {
      if (_isWatching && !texts.any((text) => _preview(text).tryEvaluate())) {
        blankFrames++;
      }
    });
  }

  bool _isWatching = true;
  int blankFrames = 0;

  void stop() => _isWatching = false;
}

/// More than the app fetches at once when it looks for a room's last message.
const _hiddenEventsBeyondOnePage = 25;

void main() {
  scenario('blocking someone leaves the room list previews in place', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    final friend = await homeserver.register('friend');
    final troll = await homeserver.register('troll');

    final harbour = await friend.createRoom('Harbour', invite: [me]);
    await me.join(harbour);
    await friend.sendText(harbour, 'Tide tables are up');

    final quay = await friend.createRoom('Quay', invite: [me]);
    await me.join(quay);
    final mooringList = await friend.sendText(quay, 'Mooring list');

    final yard = await friend.createRoom('Yard', invite: [me, troll]);
    await me.join(yard);
    await troll.join(yard);
    await friend.sendText(yard, 'Crane is free');
    await troll.sendText(yard, 'Noise in the yard');

    final workshop = await friend.createRoom('Workshop', invite: [me, troll]);
    await me.join(workshop);
    await troll.join(workshop);
    await friend.sendText(workshop, 'Lathe is free');
    await troll.sendText(workshop, 'Noise in the workshop');

    final beacon = await friend.createRoom('Beacon', invite: [me]);
    await me.join(beacon);

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(_preview('Tide tables are up'));
    await app.waitFor(_preview('Mooring list'));
    await app.waitFor(_preview('Noise in the yard'));

    for (var i = 0; i < _hiddenEventsBeyondOnePage; i++) {
      await friend.sendReaction(quay, mooringList, 'reaction $i');
    }

    await app.tap(find.text('Workshop'));
    await app.tap(_profileButtonOf('@troll:localhost'));
    await app.waitFor(find.byIcon(Icons.chevron_right_rounded));
    await app.tap(find.text('Block user'));

    bool isQuaySecondPage(RecordedRequest request) =>
        request.actor == null &&
        request.path.contains(quay) &&
        request.path.endsWith('/messages') &&
        request.query.contains('from=');
    final quaySecondPage = homeserver.requests.hold(isQuaySecondPage);

    final harbourWatch = _PreviewWatch(['Tide tables are up', 'Tide turned']);
    final quayWatch = _PreviewWatch(['Mooring list', 'Quay closed']);
    await app.tap(find.widgetWithText(FilledButton, 'Block'));

    // The new preview of a room that stayed closed can only come from fetching
    // its history again, which happens once the SDK has emptied every room.
    await app.waitFor(_preview('Crane is free'));
    await app.waitFor(_preview('Lathe is free'));

    List<RecordedRequest> historyFetches(String room) => [
      for (final request in homeserver.requests.fromApp(
        pathEnding: '/messages',
      ))
        if (request.path.contains(room) && request.status == 200) request,
    ];
    await app.waitUntil(
      'the history of Harbour',
      () => historyFetches(harbour).isNotEmpty,
    );

    // Quay is now left with a page of nothing but reactions. The room list
    // being rebuilt at this point must not take that for an empty room.
    await app.waitUntil(
      'the app asking for a second page of the history of Quay',
      () => homeserver.requests.fromApp().any(isQuaySecondPage),
    );
    await friend.sendText(beacon, 'Lamp lit');
    await app.waitFor(_preview('Lamp lit'));
    quaySecondPage.release();
    await app.waitUntil(
      'the second page of the history of Quay',
      () => historyFetches(quay).length >= 2,
    );

    // Arrives after the rooms recovered, so the watches cover all of it.
    await friend.sendText(harbour, 'Tide turned');
    await friend.sendText(quay, 'Quay closed');
    await app.waitFor(_preview('Tide turned'));
    await app.waitFor(_preview('Quay closed'));
    harbourWatch.stop();
    quayWatch.stop();

    expect(harbourWatch.blankFrames, 0);
    expect(quayWatch.blankFrames, 0);
    expect(_preview('Noise in').tryEvaluate(), isFalse);
    expect(
      homeserver.requests.fromApp(
        method: 'PUT',
        pathEnding: '/account_data/m.ignored_user_list',
      ),
      hasLength(1),
    );

    await app.tap(find.byTooltip('Back'));
    await app.shot('previews after blocking');
  });
}
