import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/headless_browser.dart';
import 'support/scenario.dart';

const _button = 'Continue with Single Sign-On';

void main() {
  scenario('a login turned down or left behind in the browser ends cleanly', (
    scenario,
  ) async {
    scenario.homeserver.offerOAuth();
    final browser = HeadlessBrowser()..install();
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

    final denial = redirect.replace(
      queryParameters: {
        'error': 'access_denied',
        'state': authorization['state']!,
      },
    );
    // A phone's session comes back to the app's scheme, a desktop's browser
    // to a port the app listens on, which answers what it is not waiting for.
    final listens = redirect.isScheme('http');
    if (listens) {
      final unused = await browser.preconnect(redirect);
      final favicon = await browser.visit(redirect.resolve('/favicon.ico'));
      expect(favicon.status, 404);
      final foreign = await browser.visit(
        redirect.replace(queryParameters: {'code': 'c', 'state': 'other'}),
      );
      expect(foreign.status, 400);
      expect(find.text('Waiting for browser…'), findsOneWidget);

      final denied = await browser.visit(denial);
      unused.destroy();
      expect(denied.body, contains('Sign-in failed'));
      expect(denied.body, isNot(contains('Signed in')));
    } else {
      // The scenarios' own app claims a scheme of its own, next to Meteor.
      if (Platform.isAndroid) {
        expect(redirect.scheme, 'com.github.imnotlxy.meteor.e2e');
      }
      expect(find.text('Waiting for browser…'), findsOneWidget);
      browser.comeBack(denial);
    }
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
    if (listens) {
      expect(await browser.isListening(left), isTrue);
    }

    browser.leave();
    await app.tap(find.byType(BackButton));
    await app.waitFor(find.text('Server Name or URL'));
    if (listens) {
      await app.waitUntil(
        'the abandoned login to stop listening',
        () async => !await browser.isListening(left),
      );
    }

    final tokenRequests = scenario.homeserver.requests.fromApp(
      method: 'POST',
      pathEnding: '/token',
    );
    expect(tokenRequests, isEmpty);
  });
}
