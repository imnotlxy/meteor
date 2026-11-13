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

/// By id, as the label carries the name, which may arrive at any point.
Finder _profileButtonOf(String userId) =>
    find.byKey(ValueKey('open-profile-$userId'));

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

/// More than one page of what a preview has to walk past.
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

    List<RecordedRequest> historyFetches(String room) => [
      for (final request in homeserver.requests.fromApp(
        pathEnding: '/messages',
      ))
        if (request.path.contains(room)) request,
    ];
    final harbourFetchesBeforeBlocking = historyFetches(harbour).length;
    final quayFetchesBeforeBlocking = historyFetches(quay).length;

    final harbourWatch = _PreviewWatch(['Tide tables are up', 'Tide turned']);
    final quayWatch = _PreviewWatch(['Mooring list', 'Quay closed']);
    await app.tap(find.widgetWithText(FilledButton, 'Block'));

    // Nothing newer than the blocked messages is left to show in these rooms,
    // so what they show now comes from older history.
    await app.waitFor(_preview('Crane is free'));
    await app.waitFor(_preview('Lathe is free'));

    await friend.sendText(harbour, 'Tide turned');
    await friend.sendText(quay, 'Quay closed');
    await app.waitFor(_preview('Tide turned'));
    await app.waitFor(_preview('Quay closed'));
    harbourWatch.stop();
    quayWatch.stop();

    expect(harbourWatch.blankFrames, 0);
    expect(quayWatch.blankFrames, 0);
    expect(_preview('Noise in').tryEvaluate(), isFalse);
    expect(historyFetches(harbour), hasLength(harbourFetchesBeforeBlocking));
    expect(historyFetches(quay), hasLength(quayFetchesBeforeBlocking));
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
