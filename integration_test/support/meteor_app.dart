import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/main.dart' as meteor;
import 'package:meteor/services/app_data_directory.dart';

import 'actor.dart';
import 'e2e_environment.dart';

/// The real app with the real Rust hub, signed in with a seeded session and
/// driven by Key, text or semantics label instead of pixel coordinates.
///
/// A process holds one running hub, so a scenario file launches the app once.
class MeteorApp {
  MeteorApp._(this._tester, this._deadline, this._semantics);

  static const _seededAccountId = 'e2e';

  /// Screenshots are for reading in a PR, at twice the 1280x720 test screen.
  static const _shotPixelRatio = 2.0;

  final WidgetTester _tester;
  final Stopwatch _deadline;
  final SemanticsHandle _semantics;

  /// Never decides a result: only stops a scenario from hanging forever.
  static const scenarioLimit = Duration(minutes: 3);

  static Future<MeteorApp> launch(
    WidgetTester tester, {
    required Uri homeserver,
    required Actor signedInAs,
  }) async {
    await _seedSession(homeserver, signedInAs);
    // The integration binding leaves text input to the real keyboard.
    tester.testTextInput.register();
    final semantics = tester.ensureSemantics();
    await meteor.main();
    return MeteorApp._(tester, Stopwatch()..start(), semantics);
  }

  static Future<void> _seedSession(Uri homeserver, Actor actor) async {
    final login = await actor.logInNewDevice();
    final dataDir = await AppDataDirectory.resolve();
    final account = await Directory('$dataDir/accounts/$_seededAccountId')
        .create(recursive: true);
    await File('${account.path}/meteor_session.json').writeAsString(
      jsonEncode({
        'homeserver_url': '$homeserver/',
        'session': {
          'Matrix': {
            'user_id': login.userId,
            'device_id': login.deviceId,
            'access_token': login.accessToken,
          },
        },
      }),
    );
    await File('$dataDir/active_account').writeAsString(_seededAccountId);
  }

  /// Pumps frames until [finder] matches something.
  Future<void> waitFor(Finder finder) =>
      waitUntil(finder.describeMatch(Plurality.one), finder.tryEvaluate);

  /// Pumps frames until [condition] holds, however long the app takes.
  Future<void> waitUntil(
    String description,
    FutureOr<bool> Function() condition,
  ) async {
    while (!await condition()) {
      if (_deadline.elapsed > scenarioLimit) {
        throw TimeoutException('gave up waiting for $description');
      }
      await _tester.pump();
    }
  }

  /// Taps [finder] once it can be hit, which something still sliding in from
  /// off the screen cannot.
  Future<void> tap(Finder finder) async {
    await waitFor(finder.hitTestable());
    await _tester.tap(finder);
    await _tester.pump();
  }

  /// Right-clicks [finder], which opens a message's menu on desktop.
  Future<void> secondaryTap(Finder finder) async {
    await waitFor(finder);
    await _tester.tap(finder, buttons: kSecondaryButton);
    await _tester.pump();
  }

  Future<void> enterText(Finder finder, String text) async {
    await waitFor(finder);
    await _tester.enterText(finder, text);
    await _tester.pump();
  }

  /// Drags the [finder]'s content up by [distance].
  Future<void> scrollUp(Finder finder, double distance) async {
    await waitFor(finder);
    await _tester.drag(finder, Offset(0, -distance));
    await _tester.pump();
  }

  /// Renders the app to `<name>.png` in the output directory.
  Future<void> shot(String name) async {
    await _tester.pump();
    final renderView = _tester.binding.renderViews.first;
    final layer = renderView.debugLayer! as OffsetLayer;
    final image = await layer.toImage(
      renderView.paintBounds,
      pixelRatio: _shotPixelRatio,
    );
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File('${E2eEnvironment.outputDir.path}/$name.png')
        .writeAsBytes(png!.buffer.asUint8List());
  }

  /// Records what the app showed when the scenario failed.
  Future<void> captureFailure() async {
    await File('${E2eEnvironment.outputDir.path}/failure-widgets.txt')
        .writeAsString(_tester.binding.rootElement?.toStringDeep() ?? '');
    await shot('failure');
  }

  /// Takes the app off the screen, ending the scenario's hold on it.
  Future<void> close() async {
    await _tester.pumpWidget(const SizedBox.shrink());
    _semantics.dispose();
    _tester.testTextInput.unregister();
  }
}
