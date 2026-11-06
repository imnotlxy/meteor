import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import 'support/headless_browser.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

const _rocketId = 'Continue with Rocket ID';

extension on MeteorApp {
  Future<void> goToServer(Uri homeserver) async {
    await enterText(
      find.widgetWithText(TextFormField, 'Server Name or URL'),
      '$homeserver',
    );
    await tap(find.text('Continue'));
  }
}

void main() {
  scenario('a legacy SSO login given up on spends no token', (scenario) async {
    final me = await scenario.homeserver.register('me');
    await me.createRoom('Rocket lab');
    scenario.homeserver.offerLegacySso(
      identityProviders: [
        {'id': 'rocket', 'name': 'Rocket ID'},
      ],
      loginToken: await me.mintLoginToken(),
    );
    final browser = HeadlessBrowser();
    UrlLauncherPlatform.instance = browser;
    final app = await scenario.launchApp();
    Uri redirectOf(Uri opened) =>
        Uri.parse(opened.queryParameters['redirectUrl']!);

    await app.goToServer(scenario.homeserver.url);
    await app.tap(find.text(_rocketId));
    await app.waitUntil('the browser to open', () => browser.opened.isNotEmpty);
    final left = redirectOf(browser.opened.single);
    expect(await browser.isListening(left), isTrue);
    await app.tap(find.byType(BackButton));
    await app.waitFor(find.text('Server Name or URL'));
    await app.waitUntil(
      'the abandoned login to stop listening',
      () async => !await browser.isListening(left),
    );

    await app.goToServer(scenario.homeserver.url);
    await app.tap(find.text(_rocketId));
    await app.waitUntil(
      'the browser to open',
      () => browser.opened.length == 2,
    );
    final overtaken = redirectOf(browser.opened.last);
    await app.enterText(
      find.widgetWithText(TextFormField, 'Username'),
      me.localpart,
    );
    await app.enterText(
      find.widgetWithText(TextFormField, 'Password'),
      me.password,
    );
    await app.tap(find.widgetWithText(FilledButton, 'Sign In'));
    await app.waitFor(find.text('Rocket lab'));
    await app.waitUntil(
      'the overtaken login to stop listening',
      () async => !await browser.isListening(overtaken),
    );

    final logins = scenario.homeserver.requests.fromApp(
      method: 'POST',
      pathEnding: '/login',
    );
    expect(logins.single.jsonBody?['type'], 'm.login.password');
  });
}
