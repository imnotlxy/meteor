import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/room_list/room_unread_badge.dart';
import 'package:meteor/widgets/account_switcher.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

const _dot = ValueKey('accountSwitcherUnreadDot');

/// The room list keeps animating behind the switcher, so nothing settles.
Future<void> _untilOpened(MeteorApp app, Finder inRoute) => app.waitUntil(
  'the account switcher to finish opening',
  () => ModalRoute.of(inRoute.evaluate().first)!.animation!.isCompleted,
);

/// The sheet of a narrow window opens with the list below its fold.
Future<void> _untilSheetShows(MeteorApp app, Finder badge) async {
  await app.waitFor(badge);
  await _untilOpened(app, badge);
  await Scrollable.ensureVisible(badge.evaluate().first);
  await app.waitUntil(
    'the badge to scroll into view',
    () => app.rectOf(badge).bottom <= 800,
  );
}

void main() {
  scenario('an account in the background stays online and shows what waits', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final other = await scenario.homeserver.register('other');
    final friend = await scenario.homeserver.register('friend');
    await me.createRoom('Rocket lab');
    final room = await friend.createRoom('Telescope club', invite: [other]);
    await other.join(room);
    final welcome = await friend.sendText(room, 'Welcome');

    final app = await scenario.launchApp(
      signedInAs: me,
      alsoSignedIn: [other],
      settings: {'themeMode': 'dark', 'language': 'zh_Hans'},
    );
    await app.waitFor(find.text('Rocket lab'));
    await app.switchTo(other);
    // The server only counts unread messages once the room has been read.
    await app.tap(find.text('Telescope club'));
    await app.waitForReadReceipt(scenario.homeserver.requests, welcome);
    await app.resize(const Size(1200, 800));
    await app.switchTo(me);
    await app.waitFor(find.text('Rocket lab'));

    await friend.sendText(room, 'One');
    await friend.sendText(room, 'Two');
    await app.waitFor(find.byKey(_dot));
    await app.shot('button-wide-dark-chinese');

    await app.tap(find.byType(AccountSwitcherButton));
    await app.waitFor(find.text('2'));
    await _untilOpened(app, find.text('2'));
    await app.shot('list-wide-dark-chinese');
    await app.pressKey(LogicalKeyboardKey.escape);

    await friend.sendText(room, 'Look at this', mentioning: [other]);
    await app.resize(const Size(400, 800));
    await app.tap(find.byType(AccountSwitcherButton));
    await _untilSheetShows(
      app,
      find.descendant(
        of: find.byType(UnreadCountBadge),
        matching: find.text('@'),
      ),
    );
    await app.shot('list-narrow-dark-chinese');
    await app.pressKey(LogicalKeyboardKey.escape);

    await app.resize(null);
    await app.switchTo(other);
    await app.waitFor(find.text('Telescope club'));
  }, skip: _onlyForegroundOnline);
}

/// Phones keep only the account in front online (`SyncPolicy`) and hear of
/// the others' news through push, which the scenarios have no server for.
final String? _onlyForegroundOnline = Platform.isAndroid || Platform.isIOS
    ? 'a phone hears of news for an account in the background only by push'
    : null;
