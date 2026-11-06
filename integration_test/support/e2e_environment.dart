import 'dart:io';

/// What `tool/e2e/run.sh` hands to a scenario through the environment.
abstract final class E2eEnvironment {
  /// Scratch space for this scenario, removed after the run.
  static Directory get workDir => Directory(_require('METEOR_E2E_WORK_DIR'));

  /// Where the scenario's screenshots and logs are collected.
  static Directory get outputDir =>
      Directory(_require('METEOR_E2E_OUTPUT_DIR'));

  static String get continuwuityBinary => _require('METEOR_E2E_CONTINUWUITY');

  static String get sdkDeviceBinary => _require('METEOR_E2E_SDK_DEVICE');

  static String _require(String name) {
    final value = Platform.environment[name];
    if (value == null) {
      throw StateError('$name is not set; run scenarios with `just e2e`');
    }
    return value;
  }
}
