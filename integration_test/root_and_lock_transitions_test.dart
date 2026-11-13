import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/widgets/root_page_switcher.dart';

import 'support/scenario.dart';

void main() {
  scenario('the root pages and the lock fade into each other without holding '
      'anything up or doing anything twice', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final roomId = await me.createRoom('Rocket lab', invite: [friend]);
    await friend.join(roomId);
    scenario.homeserver.hideOAuth();
    final requests = scenario.homeserver.requests;
    final leavingRootPage = find.descendant(
      of: find.byType(RootPageSwitcher),
      matching: find.byType(RawImage),
    );

    final app = await scenario.launchApp(appLockPin: '2580');
    await app.waitFor(find.text('Enter your PIN'));
    await app.enterPin('2580');
    await app.waitFor(find.text('Continue').hitTestable());
    expect(find.text('Enter your PIN'), findsNothing);

    await app.logInWithPassword(scenario.homeserver.url, me);
    await app.waitUntil(
      'the login page to start fading out',
      () => leavingRootPage.evaluate().isNotEmpty,
    );
    expect(
      find.text('Password'),
      findsNothing,
      reason: 'the password page fades out with the login page, not popped',
    );
    await app.waitFor(find.byType(RoomListPage));
    expect(find.byType(LoginPage), findsNothing);
    await app.waitFor(find.text('Rocket lab').hitTestable());
    await app.waitUntil(
      'the login page to have faded out',
      () => leavingRootPage.evaluate().isEmpty,
    );
    expect(find.byType(RoomListPage), findsOneWidget);
    expect(
      requests.fromApp(method: 'POST', pathEnding: '/login'),
      hasLength(1),
    );
    await app.pressKey(LogicalKeyboardKey.tab);
    await app.waitUntil(
      'Tab to reach the navigation rail of the room list faded in',
      () =>
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<NavigationRail>() !=
          null,
    );

    await app.leaveFor(AppLockController.gracePeriod);
    expect(find.text('Rocket lab'), findsNothing);
    await app.waitFor(find.text('Enter your PIN'));

    await app.enterPin('1111');
    await app.waitFor(find.text('Wrong PIN. 2 attempts left.'));
    await app.enterPin('2580');
    await app.waitFor(find.text('Rocket lab').hitTestable());
    expect(find.text('Enter your PIN'), findsNothing);

    await friend.sendText(roomId, 'Sent after the unlock');
    await app.waitFor(find.textContaining('Sent after the unlock'));
    expect(find.byType(RoomListPage), findsOneWidget);
    expect(
      requests.fromApp(method: 'POST', pathEnding: '/login'),
      hasLength(1),
    );
  });
}
