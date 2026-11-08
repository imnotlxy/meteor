import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/pages/settings_page.dart';

import 'support/scenario.dart';

/// In the chat, as opposed to the preview in the room list.
Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

void main() {
  scenario('room details and settings open beside the room list', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final launch = await friend.createRoom('Launch window', invite: [me]);
    await me.join(launch);
    final log = await friend.createRoom('Mission log', invite: [me]);
    await me.join(log);
    await friend.sendText(launch, 'Countdown starts soon');

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'notificationsEnabled': false},
    );
    final otherRoomInList = find.text('Mission log').hitTestable();

    await app.tap(find.text('Launch window'));
    await app.waitFor(_bubble('Countdown starts soon'));
    await app.tap(find.text('Launch window').last);
    await app.waitFor(find.text('Members'));
    await app.settle();
    expect(otherRoomInList, findsOneWidget);
    await app.shot('room-details-beside-list');

    await app.tap(find.byTooltip('Settings'));
    await app.waitFor(find.text('Encryption'));
    await app.settle();
    expect(otherRoomInList, findsOneWidget);
    await app.shot('settings-beside-list');

    await app.pressKey(LogicalKeyboardKey.escape);
    await app.settle();
    expect(find.byType(SettingsPage), findsNothing);
    expect(find.byType(RoomDetailsPage).hitTestable(), findsOneWidget);

    await app.tap(find.byTooltip('Settings'));
    await app.waitFor(find.text('Encryption'));
    await app.resize(const Size(400, 800));
    await app.settle();
    expect(find.text('Encryption').hitTestable(), findsOneWidget);
    expect(otherRoomInList, findsNothing);
    await app.shot('settings-single-pane');

    await app.tap(find.byTooltip('Back').hitTestable());
    await app.settle();
    expect(find.byType(RoomDetailsPage).hitTestable(), findsOneWidget);
    await app.tap(find.byTooltip('Back').hitTestable());
    await app.settle();

    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'Back on course',
    );
    await app.tap(find.byTooltip('Send message'));
    await friend.waitForText(launch, 'Back on course');

    await app.tap(find.byTooltip('Back').hitTestable());
    await app.waitFor(otherRoomInList);
    expect(find.byType(NavigationBar), findsOneWidget);
    await app.shot('list-single-pane');
  });
}
