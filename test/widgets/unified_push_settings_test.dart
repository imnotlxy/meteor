import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/push_gateway.dart';
import 'package:meteor/services/push/unified_push/push_gateway_choice.dart';
import 'package:meteor/services/push/unified_push/unified_push_provider.dart';
import 'package:meteor/widgets/unified_push_settings.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

import '../support/fake_unified_push_connector.dart';

const _ntfy = UnifiedPushDistributor(id: 'io.heckel.ntfy', name: 'ntfy');
const _other = UnifiedPushDistributor(id: 'org.other', name: 'Other');

void main() {
  late FakeUnifiedPushConnector connector;
  late UnifiedPushProvider provider;

  /// Made in the test's own zone, whose clock it runs on.
  void makeProvider() {
    connector = FakeUnifiedPushConnector([])..endpointOnRegister = null;
    provider = UnifiedPushProvider(
      connector: connector,
      gateways: PushGatewayChoice(
        dataDir: Directory.systemTemp.path,
        defaultGateway: 'http://127.0.0.1:7/_matrix/push/v1/notify',
        discover: (_) async => const PushGateway(gatewayUrl: null),
      ),
    );
    addTearDown(provider.stop);
  }

  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: UnifiedPushSettings(enabled: true)),
      ),
    );
    await tester.pump();
  }

  testWidgets('shows nothing while UnifiedPush is not in use', (tester) async {
    makeProvider();
    await show(tester);

    expect(find.byType(RadioListTile<String>), findsNothing);
    expect(find.byType(Text), findsNothing);
  });

  testWidgets('asks for a distributor to be installed, and registers with '
      'one found on looking again', (tester) async {
    makeProvider();
    await provider.start();
    await show(tester);
    expect(
      find.text(
        'Install a UnifiedPush distributor, such as ntfy, to receive '
        'notifications this way.',
      ),
      findsOneWidget,
    );

    connector.installed = [_ntfy];
    await tester.tap(find.text('Look again'));
    await tester.pump();

    expect(connector.calls, ['register io.heckel.ntfy']);
    expect(find.text('Waiting for ntfy…'), findsOneWidget);
  });

  testWidgets('lets the user choose among distributors', (tester) async {
    makeProvider();
    connector.installed = [_ntfy, _other];
    await provider.start();
    await show(tester);
    expect(
      find.text('Choose the app that delivers notifications.'),
      findsOneWidget,
    );

    await tester.tap(find.text('Other'));
    await tester.pump();

    expect(connector.calls, ['register org.other']);
    expect(find.text('Waiting for Other…'), findsOneWidget);
  });

  testWidgets('says why a registration failed', (tester) async {
    makeProvider();
    connector
      ..installed = [_ntfy]
      ..chosen = 'io.heckel.ntfy';
    await provider.start();
    await show(tester);

    for (final (reason, text) in [
      (
        UnifiedPushRegistrationFailed.unreachable,
        "ntfy isn't running. Meteor registers as soon as it starts.",
      ),
      ('NETWORK', 'ntfy could not reach its server.'),
      ('ACTION_REQUIRED', 'Open ntfy to finish setting it up.'),
      (
        UnifiedPushRegistrationFailed.nameTaken,
        "Another program holds Meteor's name on the session bus, so "
            "distributors can't reach Meteor.",
      ),
    ]) {
      connector.emit(UnifiedPushRegistrationFailed(reason));
      await tester.pump();
      await tester.pump();
      expect(find.text(text), findsOneWidget, reason: reason);
    }
  });

  testWidgets('says that the distributor ended the registration', (
    tester,
  ) async {
    makeProvider();
    connector
      ..installed = [_ntfy]
      ..ended = true;
    await provider.start();
    await show(tester);

    expect(
      find.text(
        "The distributor ended Meteor's registration. Choose a distributor "
        'to receive notifications again.',
      ),
      findsOneWidget,
    );
    expect(connector.calls, isEmpty);
  });

  testWidgets('says when distributors cannot be reached, and looks again', (
    tester,
  ) async {
    makeProvider();
    connector
      ..installed = [_ntfy]
      ..unavailable = 'no bus';
    await provider.start();
    await show(tester);
    expect(
      find.text(
        "Meteor can't reach the distributors on this device right now.",
      ),
      findsOneWidget,
    );

    connector.unavailable = null;
    await tester.tap(find.text('Look again'));
    await tester.pump();

    expect(connector.calls, ['register io.heckel.ntfy']);
  });
}
