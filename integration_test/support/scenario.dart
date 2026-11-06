import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'actor.dart';
import 'meteor_app.dart';
import 'test_homeserver.dart';

/// What a scenario body works with: its server, and the app once launched.
class Scenario {
  Scenario._(this._tester, this.homeserver);

  final WidgetTester _tester;
  final TestHomeserver homeserver;
  MeteorApp? _app;

  /// Without [signedInAs] the app starts on the sign-in page. [settings] are
  /// what the app finds in its settings file on starting. [alsoSignedIn] are
  /// accounts next to the one that starts.
  Future<MeteorApp> launchApp({
    Actor? signedInAs,
    List<Actor> alsoSignedIn = const [],
    Map<Actor, String> damagedStores = const {},
    Map<String, Object?> settings = const {},
  }) async => _app = await MeteorApp.launch(
    _tester,
    homeserver: homeserver.url,
    signedInAs: signedInAs,
    alsoSignedIn: alsoSignedIn,
    damagedStores: damagedStores,
    settings: settings,
  );
}

/// Past [MeteorApp.scenarioLimit], for what does not wait through the app,
/// such as an actor waiting for a message that never comes.
const _hangLimit = Duration(minutes: 4);

/// Declares the end-to-end scenario of a test file, on a homeserver of its
/// own that is gone again afterwards, whether the scenario passed or not.
void scenario(String description, Future<void> Function(Scenario) body) {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(description, (tester) async {
    final homeserver = await TestHomeserver.start();
    final scenario = Scenario._(tester, homeserver);
    try {
      await body(scenario).timeout(_hangLimit);
    } catch (_) {
      await scenario._app?.captureFailure();
      rethrow;
    } finally {
      await scenario._app?.close();
      await homeserver.stop();
    }
  });
}
