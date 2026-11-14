import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/scenario.dart';

void main() {
  scenario(
    'a homeserver without HTTPS off this device is asked about '
    'before signing in',
    (scenario) async {
      final me = await scenario.homeserver.register('me');
      await me.createRoom('Rocket lab');
      scenario.homeserver.hideOAuth();
      // An IPv4-mapped address reaches the same server, yet does not count as
      // this device.
      final elsewhere = scenario.homeserver.url.replace(
        host: '::ffff:127.0.0.1',
      );
      final serverField = find.widgetWithText(
        TextFormField,
        'Server Name or URL',
      );
      final asked = find.text('Connection without encryption');

      final app = await scenario.launchApp();
      await app.enterText(serverField, '$elsewhere');
      await app.tap(find.text('Continue'));
      await app.waitFor(asked);
      await app.settle();
      await app.shot('plaintext-asked');

      await app.tap(find.text('Cancel'));
      await app.waitUntil(
        'the question to close',
        () => asked.evaluate().isEmpty,
      );
      expect(find.widgetWithText(TextFormField, 'Password'), findsNothing);
      final requests = scenario.homeserver.requests;
      expect(requests.fromApp(method: 'POST', pathEnding: '/login'), isEmpty);

      await app.tap(find.text('Continue'));
      await app.tap(find.text('Continue without encryption'));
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
    },
    // Windows opens IPv6 sockets for IPv6 only, so the IPv4-mapped address
    // leads nowhere there, and no other address reaches the server, which
    // only listens on loopback, without counting as this device.
    skip: Platform.isWindows
        ? 'an IPv4-mapped address does not reach IPv4 servers on Windows'
        : null,
  );
}
