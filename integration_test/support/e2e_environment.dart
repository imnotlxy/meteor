import 'dart:io';

import 'remote_homeservers.dart';

/// What `tool/e2e/run.sh`, or `tool/e2e/windows.sh`, hands to a scenario
/// through the environment.
abstract final class E2eEnvironment {
  /// Scratch space for this scenario, removed after the run.
  static Directory get workDir => Directory(_require('METEOR_E2E_WORK_DIR'));

  /// Where the scenario's screenshots and logs are collected.
  static Directory get outputDir =>
      Directory(_require('METEOR_E2E_OUTPUT_DIR'));

  static String get scenario => _require('METEOR_E2E_SCENARIO');

  static String get continuwuityBinary => _require('METEOR_E2E_CONTINUWUITY');

  static String get headlessBinary => _require('METEOR_E2E_HEADLESS');

  /// Where homeservers start when they can't on this machine.
  static RemoteHomeservers? get remoteHomeservers =>
      switch (Platform.environment['METEOR_E2E_HOMESERVERS']) {
        final url? => RemoteHomeservers(Uri.parse(url), scenario),
        null => null,
      };

  static String _require(String name) {
    final value = Platform.environment[name];
    if (value == null) {
      throw StateError('$name is not set; run scenarios with `just e2e`');
    }
    return value;
  }
}
