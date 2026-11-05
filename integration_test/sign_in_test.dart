import 'package:flutter_test/flutter_test.dart';

import 'support/scenario.dart';

void main() {
  scenario('a seeded session opens on the room list', (scenario) async {
    final me = await scenario.homeserver.register('me');
    await me.createRoom('Rocket lab');
    await me.createRoom('Telescope club');

    final app = await scenario.launchApp(signedInAs: me);

    await app.waitFor(find.text('Rocket lab'));
    await app.waitFor(find.text('Telescope club'));
    await app.shot('room-list');
  });
}
