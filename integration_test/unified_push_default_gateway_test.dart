import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/push/unified_push/push_gateway_choice.dart';

import 'support/scenario.dart';
import 'support/test_distributor.dart';

void main() {
  scenario('takes the default gateway for an endpoint whose server has none', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final server = await LocalPushServer.start(hasGateway: false);
    addTearDown(server.close);
    // Stands in for UnifiedPush's public gateway, which no test may reach.
    final fallback = await LocalPushServer.start(hasGateway: true);
    addTearDown(fallback.close);
    PushGatewayChoice.debugDefaultGatewayOverride = fallback.gatewayUrl;
    addTearDown(() => PushGatewayChoice.debugDefaultGatewayOverride = null);
    final distributor = await TestDistributor.start(server);
    addTearDown(distributor.close);

    final app = await scenario.launchApp(signedInAs: me);
    await chooseUnifiedPush(app);
    await app.waitUntil(
      'the distributor giving out an endpoint',
      () => distributor.endpoint != null,
    );

    await waitForPushers(app, me, [
      (distributor.endpoint!, fallback.gatewayUrl),
    ]);
    expect(server.discoveries, greaterThan(0));
    expect(fallback.discoveries, 0);
  }, skip: Platform.isLinux ? null : onlyLinuxHasUnifiedPush);
}
