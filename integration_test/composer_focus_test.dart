import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_search.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

final _roomPage = find.byWidgetPredicate(
  (widget) => widget is ChatRoomPage && widget.threadRootEventId == null,
);

final _threadPane = find.byWidgetPredicate(
  (widget) => widget is ChatRoomPage && widget.threadRootEventId != null,
);

Finder _composerIn(Finder page) =>
    find.descendant(of: page, matching: find.byType(EditableText));

/// In the room, as opposed to the room list. The thread pane is part of the
/// room's page and comes after the room in it.
Finder _bubble(String text) => find.descendant(
  of: _roomPage,
  matching: find.textContaining(text, findRichText: true),
);

bool _hasFocus(MeteorApp app, Finder composer) =>
    app.widget<EditableText>(composer).focusNode.hasFocus;

Future<void> _replyInThread(MeteorApp app, String text) async {
  await app.waitFor(_bubble(text));
  await app.secondaryTap(_bubble(text).first);
  await app.waitFor(find.text('Reply'));
  // An open thread pane has the same title, and the menu is above it.
  await app.tap(find.text('Reply in thread').last);
}

/// Leaves the room beside the room list wide enough to keep a thread in a
/// side pane instead of opening it as a page of its own.
const _wideEnoughForThreadPane = Size(1600, 900);

void main() {
  scenario('the composer takes the focus only when the user is to type', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Watch room', invite: [me]);
    await me.join(room);
    await friend.sendText(room, 'Who has the next watch?');

    final app = await scenario.launchApp(signedInAs: me);
    await app.resize(_wideEnoughForThreadPane);
    await app.tap(find.text('Watch room'));
    await app.waitFor(_bubble('Who has the next watch?'));

    await app.waitFor(_composerIn(_roomPage));
    final roomComposer = _composerIn(_roomPage).first;
    FocusManager.instance.primaryFocus?.unfocus();
    await app.waitUntil(
      'the composer to lose the focus',
      () => !_hasFocus(app, roomComposer),
    );

    await app.tap(find.byTooltip('Search messages'));
    await app.waitFor(find.byType(RoomMessageSearchPage));
    await app.tap(find.byTooltip('Back'));
    await app.waitUntil(
      'the search page to close',
      () => !find.byType(RoomMessageSearchPage).tryEvaluate(),
    );
    expect(_hasFocus(app, roomComposer), isFalse, reason: 'search cancelled');

    await _replyInThread(app, 'Who has the next watch?');
    final threadComposer = _composerIn(_threadPane);
    await app.waitFor(threadComposer);
    await app.waitUntil(
      'the thread composer to take the focus',
      () => _hasFocus(app, threadComposer),
    );

    await app.tap(roomComposer);
    await app.waitUntil(
      'the room composer to take the focus',
      () => _hasFocus(app, roomComposer),
    );

    await _replyInThread(app, 'Who has the next watch?');
    await app.waitUntil(
      'the open thread composer to take the focus back',
      () => _hasFocus(app, threadComposer),
    );
    await app.shot('thread-composer-focused');
  });
}
