import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';

import 'support/scenario.dart';

void main() {
  scenario('a public room anyone may read is previewed with its history '
      'before it is joined', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final host = await scenario.homeserver.register('host');
    final club = await host.createRoom(
      'Book Club',
      aliasLocalPart: 'club',
      isPublic: true,
    );
    await host.setState(club, 'm.room.history_visibility', '', {
      'history_visibility': 'world_readable',
    });
    await host.setState(club, 'm.room.topic', '', {'topic': 'Books, mostly'});
    await host.sendText(club, 'Welcome to the club');
    await host.sendText(club, 'This month we read Solaris');
    await host.publishToDirectory(club);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(
      find.byTooltip(
        isDesktopPlatform(defaultTargetPlatform)
            ? 'New Chat (${primaryShortcutLabel('N', defaultTargetPlatform)})'
            : 'New Chat',
      ),
    );
    await app.tap(find.text('Discover'));
    await app.tap(find.widgetWithText(ListTile, 'Book Club'));

    final sheet = find.byType(BottomSheet);
    final history = find.byKey(const ValueKey('room-preview-history'));
    await app.waitFor(
      find.descendant(
        of: history,
        matching: find.textContaining(
          'This month we read Solaris',
          findRichText: true,
        ),
      ),
    );
    expect(
      find.descendant(
        of: history,
        matching: find.textContaining(
          'Welcome to the club',
          findRichText: true,
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sheet, matching: find.text('Books, mostly')),
      findsOneWidget,
    );
    await app.settle();
    await app.shot('preview');
    await app.resize(const Size(412, 915));
    await app.waitFor(history);
    await app.settle();
    await app.shot('preview-narrow');
    await app.resize(null);
    await app.waitFor(history);

    final requests = scenario.homeserver.requests;
    final readWithoutJoining = requests.fromApp(pathEnding: '/messages');
    expect(readWithoutJoining.single.path, contains(club));
    expect(readWithoutJoining.single.status, 200);
    expect(
      requests.fromApp(method: 'POST').where((r) => r.path.contains('/join')),
      isEmpty,
    );
    expect(await host.joinedMembers(club), isNot(contains(me.userId)));

    await app.tap(
      find.descendant(
        of: sheet,
        matching: find.widgetWithText(FilledButton, 'Join'),
      ),
    );
    await app.waitFor(find.byType(ChatRoomPage));
    expect(await host.joinedMembers(club), contains(me.userId));
  });
}
