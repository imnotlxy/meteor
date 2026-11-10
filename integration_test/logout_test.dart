import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show FilledButton;

import 'support/scenario.dart';

void main() {
  scenario('logging out removes the device from the server', (scenario) async {
    final me = await scenario.homeserver.register('me');
    await me.createRoom('Rocket lab');
    scenario.homeserver.hideOAuth();
    final devicesBefore = await me.deviceIds();

    final app = await scenario.launchApp();
    await app.logInWithPassword(scenario.homeserver.url, me);
    await app.waitFor(find.text('Rocket lab'));
    final appDevices = (await me.deviceIds()).difference(devicesBefore);
    expect(appDevices, hasLength(1));

    await app.tap(find.byTooltip('Settings'));
    await app.scrollUp(find.text('Encryption'), 3000);
    await app.tap(find.text('Logout'));
    await app.tap(find.widgetWithText(FilledButton, 'Logout'));
    await app.waitFor(find.widgetWithText(FilledButton, 'Continue'));

    final requests = scenario.homeserver.requests.fromApp();
    final logout = requests.lastIndexWhere(
      (request) => request.path.endsWith('/logout'),
    );
    expect(requests[logout].status, 200);
    final afterLogout = requests.skip(logout + 1);
    expect(
      afterLogout.where((request) => request.path.endsWith('/sync')),
      isEmpty,
    );
    await app.waitUntil(
      "the app's device gone from the server",
      () async => (await me.deviceIds()).intersection(appDevices).isEmpty,
    );
  });
}
