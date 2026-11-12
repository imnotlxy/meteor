import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

bool _isFocusedWithin<T extends Widget>() =>
    FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<T>() !=
    null;

void main() {
  scenario('the keyboard works beside the empty detail pane from the start', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    await me.createRoom('Harbour watch');

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(find.text('Harbour watch'));
    expect(find.text('Select a room'), findsOneWidget);

    await app.pressKey(LogicalKeyboardKey.tab);
    await app.waitUntil(
      'Tab to reach the navigation rail',
      _isFocusedWithin<NavigationRail>,
    );
    await app.shot('tab-from-the-start');

    await app.tap(find.text('Harbour watch'));
    await app.waitUntil(
      'the composer of the opened room to take the focus',
      () =>
          _isFocusedWithin<EditableText>() && _isFocusedWithin<ChatRoomPage>(),
    );
  });
}
