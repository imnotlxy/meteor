import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';

import 'support/headless_browser.dart';
import 'support/scenario.dart';

const _rocketId = 'Continue with Rocket ID';
const _rocketIconUri = 'mxc://sso.example.org/rocket';
const _narrow = Size(400, 720);
final _rocketIcon = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAZ0lEQVR42u3XQQ4AEAxE0S5c0/3d'
  'ggMIQbUdMRLr/1a0Iq+dklOd3ZCoKeY0rkZowyrI7fgWwiq+jAgFWMenCK/4EPE3wDveIQgggIBw'
  'AF9CCED4d8yJCGYohRjLIRYTmNUMYjm1PA1F5GG7eitwvwAAAABJRU5ErkJggg==',
);

void main() {
  scenario('a legacy SSO login signs in at the provider of its button', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    await me.createRoom('Rocket lab');
    scenario.homeserver.offerLegacySso(
      identityProviders: [
        {'id': 'rocket', 'name': 'Rocket ID', 'icon': _rocketIconUri},
        {'id': 'probe', 'name': 'Probe Pass'},
      ],
      loginToken: await me.mintLoginToken(),
      icons: {_rocketIconUri: _rocketIcon},
    );
    final browser = HeadlessBrowser()..install();
    final app = await scenario.launchApp();
    await app.enterText(
      find.widgetWithText(TextFormField, 'Server Name or URL'),
      '${scenario.homeserver.url}',
    );
    await app.tap(find.text('Continue'));
    await app.waitFor(find.text(_rocketId));
    await app.waitUntil(
      'the provider icon to show',
      () => find.byType(Image).evaluate().isNotEmpty,
    );
    await app.settle();
    await app.shot('providers');
    await app.resize(_narrow);
    await app.settle();
    await app.shot('providers-narrow');
    await app.resize(null);
    await app.settings.setThemeMode(ThemeMode.dark);
    await app.settle();
    await app.shot('providers-dark');
    await app.settings.setLanguage(AppLanguage.simplifiedChinese);
    await app.waitFor(find.text('使用 Rocket ID 继续'));
    await app.settle();
    await app.shot('providers-zh');
    await app.settings.setLanguage(AppLanguage.english);
    await app.settings.setThemeMode(ThemeMode.light);

    await app.tap(find.text(_rocketId));
    await app.waitUntil('the browser to open', () => browser.opened.isNotEmpty);
    expect(browser.opened.single.path, endsWith('/login/sso/redirect/rocket'));

    final requests = scenario.homeserver.requests;
    final exchange = requests.hold(
      (request) => request.method == 'POST' && request.path.endsWith('/login'),
    );
    final result = browser.visit(browser.opened.single);
    await app.waitFor(find.text('Finishing sign-in…'));
    expect(find.text('Cancel'), findsNothing);
    await app.shot('finishing');
    await app.resize(_narrow);
    await app.shot('finishing-narrow');
    await app.resize(null);
    await app.settings.setThemeMode(ThemeMode.dark);
    await app.settings.setLanguage(AppLanguage.simplifiedChinese);
    await app.waitFor(find.text('正在完成登录…'));
    await app.shot('finishing-dark-zh');
    await app.settings.setLanguage(AppLanguage.english);
    await app.settings.setThemeMode(ThemeMode.light);

    exchange.release();
    // A desktop's browser shows the page of the port it came back to, while
    // the session of iOS closes once it hands the app its scheme.
    final redirect = Uri.parse(
      browser.opened.single.queryParameters['redirectUrl']!,
    );
    final page = await result;
    if (redirect.isScheme('http')) {
      expect(page.body, contains('Signed in'));
    }
    await app.waitFor(find.text('Rocket lab'));

    final logins = requests.fromApp(method: 'POST', pathEnding: '/login');
    expect(logins.single.jsonBody?['type'], 'm.login.token');
    expect(logins.single.status, 200);
  });
}
