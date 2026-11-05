import 'package:flutter_test/flutter_test.dart';

import 'support/scenario.dart';

void main() {
  scenario('a password login asks for no refresh token', (scenario) async {
    final me = await scenario.homeserver.register('me');
    await me.createRoom('Rocket lab');
    scenario.homeserver.hideOAuth();

    final app = await scenario.launchApp();
    await app.logInWithPassword(scenario.homeserver.url, me);
    await app.waitFor(find.text('Rocket lab'));

    final requests = scenario.homeserver.requests;
    final login = requests.fromApp(method: 'POST', pathEnding: '/login').single;
    expect(login.status, 200);
    expect(login.jsonBody, isNot(contains('refresh_token')));
    expect(requests.fromApp(pathEnding: '/refresh'), isEmpty);
  });
}
