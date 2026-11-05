import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/widgets/anchored_overlay_layout.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

/// In the chat, as opposed to the preview in the room list.
Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

final _menuRow = find.text('Reply');

final _menu = find
    .ancestor(of: _menuRow, matching: find.byType(Material))
    .first;

final _menuFade = find
    .ancestor(of: _menuRow, matching: find.byType(FadeTransition))
    .first;

/// More than the space between a bubble's edge and its text.
const _bubblePadding = 24.0;

final _reactionPill = find
    .descendant(
      of: find.byType(AnchoredOverlayLayout),
      matching: find.byWidgetPredicate(
        (widget) => widget is Material && widget.shape is StadiumBorder,
      ),
    )
    .first;

/// Right-clicks [text] and leaves the menu open as a long press would have it:
/// lined up with the bubble rather than with the pointer.
Future<void> _expectMenuLinedUpWith(
  MeteorApp app,
  String text,
  String shotName, {
  required bool isOwn,
}) async {
  final message = _bubble(text);
  await app.waitFor(message.hitTestable());
  await app.secondaryTap(message);
  await app.waitFor(_menuRow.hitTestable());
  // Not settle(): an open menu follows its anchor with a callback every frame.
  await app.waitUntil(
    'the menu to finish opening',
    () => app.widget<FadeTransition>(_menuFade).opacity.value == 1,
  );
  await app.shot(shotName);

  final messageRect = app.rectOf(message);
  for (final (name, rect) in [
    ('menu', app.rectOf(_menu)),
    ('reaction bar', app.rectOf(_reactionPill)),
  ]) {
    final distance = isOwn
        ? rect.right - messageRect.right
        : messageRect.left - rect.left;
    expect(distance, inInclusiveRange(0, _bubblePadding), reason: name);
  }

  await app.pressKey(LogicalKeyboardKey.escape);
  await app.waitUntil('the menu to close', () => !_menuRow.tryEvaluate());
}

void main() {
  scenario('a right click opens the long press menu on the bubble', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Chart room', invite: [me]);
    await me.join(room);
    final longText = 'Soundings along the channel ' * 6;
    await friend.sendText(room, longText);
    for (var line = 1; line <= 5; line++) {
      await friend.sendText(room, 'Spacer $line');
    }
    await friend.sendText(room, 'Bearing north');
    await me.sendText(room, 'Bearing south');

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Chart room'));

    await _expectMenuLinedUpWith(
      app,
      'Bearing north',
      'menu-on-theirs',
      isOwn: false,
    );
    await _expectMenuLinedUpWith(
      app,
      'Bearing south',
      'menu-on-own',
      isOwn: true,
    );
    await _expectMenuLinedUpWith(
      app,
      longText.trim(),
      'menu-on-long',
      isOwn: false,
    );
  });
}
