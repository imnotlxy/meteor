import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

const _narrow = Size(420, 800);

final _timeline = find
    .descendant(
      of: find.byType(ChatRoomPage),
      matching: find.byType(Scrollable),
    )
    .first;

final _toNewest = find.byIcon(Icons.arrow_downward).hitTestable();
final _back = find.byIcon(Icons.undo).hitTestable();

/// In the chat, as opposed to the preview in the room list.
Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

double _scrollOffset() =>
    ((_timeline.evaluate().single as StatefulElement).state as ScrollableState)
        .position
        .pixels;

double _bottomOf(Finder finder) {
  final box = finder.evaluate().first.renderObject! as RenderBox;
  return box.localToGlobal(box.size.bottomRight(Offset.zero)).dy;
}

double _gapBelow(Finder finder) => _bottomOf(_timeline) - _bottomOf(finder);

/// Scrolls far enough into the history for the button to show.
Future<void> _scrollIntoHistory(MeteorApp app) async {
  await app.scrollDown(_timeline, 500);
  await app.settle();
  await app.scrollDown(_timeline, 500);
  await app.settle();
  await app.scrollDown(_timeline, 500);
  await app.settle();
}

Future<void> _shootEveryLook(MeteorApp app, String name) async {
  await app.settle();
  await app.shot('$name-wide');
  await app.settings.setThemeMode(ThemeMode.dark);
  await app.settle();
  await app.shot('$name-wide-dark');
  await app.settings.setLanguage(AppLanguage.simplifiedChinese);
  await app.settle();
  await app.shot('$name-wide-dark-zh');
  await app.resize(_narrow);
  await app.settle();
  await app.shot('$name-narrow-dark-zh');
  await app.settings.setThemeMode(ThemeMode.light);
  await app.settle();
  await app.shot('$name-narrow-zh');
  await app.settings.setLanguage(AppLanguage.english);
  await app.resize(null);
  await app.settle();
}

void main() {
  scenario(
    'one button leads to the newest message, another back after a jump',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      final friend = await scenario.homeserver.register('friend');
      final room = await friend.createRoom('Deep space log', invite: [me]);
      await me.join(room);
      final first = await friend.sendText(room, 'The very first entry');
      for (var i = 1; i < 60; i++) {
        await friend.sendText(room, 'Log entry $i');
      }
      await friend.sendText(room, 'About that one', replyingTo: first);
      await friend.sendText(room, 'Log entry 61');

      final app = await scenario.launchApp(
        signedInAs: me,
        settings: {'notificationsEnabled': false},
      );
      await app.tap(find.text('Deep space log'));
      await app.waitFor(_bubble('Log entry 61'));
      await app.settle();
      final restingGap = _gapBelow(_bubble('Log entry 61'));

      await _scrollIntoHistory(app);
      await app.waitFor(_toNewest);
      expect(_back, findsNothing);

      // Arrives somewhere around the scroll, whichever frame that is.
      final arriving = friend.sendText(room, 'Log entry 62');
      await app.tap(_toNewest);
      await arriving;
      await app.waitFor(_bubble('Log entry 62'));
      await app.settle();
      expect(_scrollOffset(), 0);
      expect(_gapBelow(_bubble('Log entry 62')), closeTo(restingGap, 1));
      expect(_toNewest, findsNothing);

      await _scrollIntoHistory(app);
      await app.waitFor(_toNewest);
      await _shootEveryLook(app, 'to-newest');
      await app.tap(_toNewest);
      await app.settle();
      expect(_scrollOffset(), 0);

      await app.scrollDown(_timeline, 60);
      await app.settle();
      expect(_scrollOffset(), greaterThan(0));
      final offsetBeforeJump = _scrollOffset();
      await app.tap(_bubble('The very first entry').first);
      await app.waitFor(_back);
      expect(_toNewest, findsOneWidget);
      await _shootEveryLook(app, 'back');

      await app.tap(_back);
      await app.settle();
      expect(_scrollOffset(), closeTo(offsetBeforeJump, 1));
      expect(_back, findsNothing);

      await app.tap(_bubble('The very first entry').first);
      await app.waitFor(_back);
      await app.tap(_toNewest);
      await app.settle();
      expect(_scrollOffset(), 0);
      expect(_back, findsNothing);
      expect(_toNewest, findsNothing);
    },
  );
}
