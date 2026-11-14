import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

import 'actor.dart';
import 'meteor_app.dart';
import 'qr_frames.dart';
import 'scenario_runner.dart' show skipHere;
import 'test_homeserver.dart';

/// What a scenario body works with: its server, and the app once launched.
class Scenario {
  Scenario._(this._tester, this.homeserver);

  final WidgetTester _tester;
  final TestHomeserver homeserver;
  MeteorApp? _app;

  /// Without [signedInAs] the app starts on the sign-in page. [settings] are
  /// what the app finds in its settings file on starting. [alsoSignedIn] are
  /// accounts next to the one that starts. With [appLockPin] the app starts
  /// locked with that PIN.
  Future<MeteorApp> launchApp({
    Actor? signedInAs,
    List<Actor> alsoSignedIn = const [],
    Map<Actor, String> damagedStores = const {},
    Map<String, Object?> settings = const {},
    String? appLockPin,
  }) async => _app = await MeteorApp.launch(
    _tester,
    homeserver: homeserver.url,
    signedInAs: signedInAs,
    alsoSignedIn: alsoSignedIn,
    damagedStores: damagedStores,
    settings: settings,
    appLockPin: appLockPin,
  );
}

/// Past [MeteorApp.scenarioLimit], for what does not wait through the app,
/// such as an actor waiting for a message that never comes.
const _hangLimit = Duration(minutes: 4);

/// Declares the end-to-end scenario of a test file, on a homeserver of its
/// own that is gone again afterwards, whether the scenario passed or not.
/// The app sees no camera unless the scenario hands it one, as the host's
/// cameras would change what verification offers.
///
/// A scenario that checks what only some platforms have gives [skip] on the
/// others, saying why.
void scenario(
  String description,
  Future<void> Function(Scenario) body, {
  String? skip,
}) {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (skip != null) {
    skipHere(skip);
    return;
  }
  testWidgets(description, (tester) async {
    final homeserver = await TestHomeserver.start();
    final scenario = Scenario._(tester, homeserver);
    QrCameraBackend.debugOverride = NoQrCamera();
    try {
      await body(scenario).timeout(_hangLimit);
    } catch (_) {
      await scenario._app?.captureFailure();
      rethrow;
    } finally {
      await scenario._app?.close();
      await homeserver.stop();
      QrCameraBackend.debugOverride = null;
    }
  });
}
