import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

void main() {
  scenario('the sign-in page tells why a server address leads nowhere', (
    scenario,
  ) async {
    final website = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(website.close);
    website.listen((request) {
      request.response
        ..statusCode = HttpStatus.notFound
        ..headers.contentType = ContentType.html
        ..write('<html>Nothing here</html>');
      request.response.close();
    });

    final app = await scenario.launchApp();

    await app.tryServer('not a server');
    await app.waitFor(find.textContaining("doesn't look like a server"));
    await app.shot('invalid-address');

    // A resolver that answers for every name, as some proxies do, finds
    // even this one, and the app rightly says it could not connect.
    if (await _resolves(_unknownHost)) {
      stdout.writeln('$_unknownHost resolves here, so its step is left out');
    } else {
      await app.tryServer(_unknownHost);
      await app.waitFor(find.textContaining('Could not find this server'));
      await app.shot('server-not-found');
    }

    await app.tryServer('http://127.0.0.1:${website.port}');
    await app.waitFor(find.textContaining("isn't a Matrix homeserver"));
    await app.shot('not-matrix');

    await app.tryServer(scenario.homeserver.url.toString());
    await app.waitFor(find.text('Continue with Single Sign-On'));
  });
}

/// A name no resolver should know (RFC 6761).
const _unknownHost = 'no-such-host.invalid';

Future<bool> _resolves(String host) async {
  try {
    return (await InternetAddress.lookup(host)).isNotEmpty;
  } on SocketException {
    return false;
  }
}

extension on MeteorApp {
  Future<void> tryServer(String address) async {
    await enterText(find.byType(TextFormField), address);
    await tap(find.text('Continue'));
  }
}
