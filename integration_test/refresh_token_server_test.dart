import 'package:flutter/widgets.dart' show Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show FilledButton, ThemeMode;
import 'package:meteor/app_settings.dart';

import 'support/scenario.dart';

const _narrow = Size(400, 720);

void main() {
  scenario('a server insisting on refresh tokens is refused', (scenario) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    homeserver
      ..hideOAuth()
      ..addToLoginResponses({'refresh_token': 'unasked-for'});

    final app = await scenario.launchApp();
    await app.logInWithPassword(homeserver.url, me);

    await app.waitFor(find.textContaining('requires refresh tokens'));
    final logins = homeserver.requests.fromApp(
      method: 'POST',
      pathEnding: '/login',
    );
    final logouts = homeserver.requests.fromApp(
      method: 'POST',
      pathEnding: '/logout',
    );
    expect(logins, hasLength(1));
    expect(logins.single.jsonBody, isNot(contains('refresh_token')));
    expect(logouts.single.status, 200);
    expect(homeserver.requests.fromApp(pathEnding: '/sync'), isEmpty);
    await app.settle();
    await app.shot('refused-wide');

    await app.resize(_narrow);
    await app.shot('refused-narrow');

    await app.settings.setThemeMode(ThemeMode.dark);
    await app.settle();
    await app.shot('refused-narrow-dark');
    await app.resize(null);
    await app.shot('refused-wide-dark');

    await app.settings.setLanguage(AppLanguage.simplifiedChinese);
    await app.tap(find.widgetWithText(FilledButton, '登录'));
    await app.waitFor(find.textContaining('刷新令牌'));
    await app.settle();
    await app.resize(_narrow);
    await app.shot('refused-narrow-dark-zh');
    await app.resize(null);
    await app.shot('refused-wide-dark-zh');
    await app.settings.setThemeMode(ThemeMode.light);
    await app.settle();
    await app.shot('refused-wide-zh');
    await app.resize(_narrow);
    await app.shot('refused-narrow-zh');
  });
}
