import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import 'support/headless_browser.dart';
import 'support/scenario.dart';

const _button = 'Continue with Single Sign-On';

void main() {
  scenario('a login turned down or left behind in the browser ends cleanly', (
    scenario,
  ) async {
    scenario.homeserver.offerOAuth();
    final browser = HeadlessBrowser();
    UrlLauncherPlatform.instance = browser;
    final app = await scenario.launchApp();
    await app.enterText(
      find.widgetWithText(TextFormField, 'Server Name or URL'),
      '${scenario.homeserver.url}',
    );
    await app.tap(find.text('Continue'));

    await app.tap(find.text(_button));
    await app.waitUntil('the browser to open', () => browser.opened.isNotEmpty);
    final authorization = browser.opened.single.queryParameters;
    final redirect = Uri.parse(authorization['redirect_uri']!);

    final unused = await browser.preconnect(redirect);
    final favicon = await browser.visit(redirect.resolve('/favicon.ico'));
    expect(favicon.status, 404);
    final foreign = await browser.visit(
      redirect.replace(queryParameters: {'code': 'c', 'state': 'other'}),
    );
    expect(foreign.status, 400);
    expect(find.text('Waiting for browser…'), findsOneWidget);

    final denied = await browser.visit(
      redirect.replace(
        queryParameters: {
          'error': 'access_denied',
          'state': authorization['state']!,
        },
      ),
    );
    unused.destroy();
    expect(denied.body, contains('Sign-in failed'));
    expect(denied.body, isNot(contains('Signed in')));
    await app.waitFor(find.text('The sign-in was cancelled in the browser'));
    await app.shot('turned-down');

    await app.tap(find.text(_button));
    await app.waitUntil(
      'the browser to open',
      () => browser.opened.length == 2,
    );
    final left = Uri.parse(
      browser.opened.last.queryParameters['redirect_uri']!,
    );
    expect(await browser.isListening(left), isTrue);

    await app.tap(find.byType(BackButton));
    await app.waitFor(find.text('Server Name or URL'));
    await app.waitUntil(
      'the abandoned login to stop listening',
      () async => !await browser.isListening(left),
    );

    final tokenRequests = scenario.homeserver.requests.fromApp(
      method: 'POST',
      pathEnding: '/token',
    );
    expect(tokenRequests, isEmpty);
  });
}
