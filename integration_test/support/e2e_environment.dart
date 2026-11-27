import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart' show Utf8, Utf8Pointer, StringUtf8Pointer, malloc;

import 'remote_homeservers.dart';

/// What `tool/e2e/run.sh`, or `tool/e2e/remote.sh`, hands to a scenario
/// through the environment, or, as an Android app is started without one,
/// through the app's arguments, each `NAME=value`.
abstract final class E2eEnvironment {
  /// The arguments of the app's `main`, set before a scenario runs.
  static List<String> arguments = const [];

  /// Scratch space for this scenario, removed after the run.
  static Directory get workDir => Directory(_require('METEOR_E2E_WORK_DIR'));

  /// Where the scenario's screenshots and logs are collected.
  static Directory get outputDir =>
      Directory(_require('METEOR_E2E_OUTPUT_DIR'));

  static String get scenario => _require('METEOR_E2E_SCENARIO');

  static String? get scenarioOrNull => _value('METEOR_E2E_SCENARIO');

  static String get continuwuityBinary => _require('METEOR_E2E_CONTINUWUITY');

  static String get headlessBinary => _require('METEOR_E2E_HEADLESS');

  /// The UnifiedPush helper `meteor-unifiedpush` the Flatpak's session bus
  /// starts for pushes while the app does not run.
  static String get unifiedPushHelper => _require('METEOR_E2E_UNIFIEDPUSH');

  /// Where the session bus of the sandbox looks for services to start
  /// (`tool/e2e/session-bus.conf`).
  static Directory get busServices => Directory('/tmp/dbus-services');

  /// Whether the machine the app records from has an audio input, as
  /// `tool/e2e/macos/audio_input.sh` finds for a Mac; null where the run does
  /// not look, as nothing there records from the machine's own.
  static bool? get audioInput => switch (_value('METEOR_E2E_AUDIO_INPUT')) {
    'yes' => true,
    'no' => false,
    null => null,
    final other => throw StateError('METEOR_E2E_AUDIO_INPUT is "$other"'),
  };

  /// Where homeservers start when they can't on this machine.
  static RemoteHomeservers? get remoteHomeservers =>
      switch (_value('METEOR_E2E_HOMESERVERS')) {
        final url? => RemoteHomeservers(Uri.parse(url), scenario),
        null => null,
      };

  static String? _value(String name) =>
      Platform.environment[name] ??
      (Platform.isIOS ? _getenv(name) : null) ??
      arguments
          .where((argument) => argument.startsWith('$name='))
          .map((argument) => argument.substring(name.length + 1))
          .lastOrNull;

  static String _require(String name) {
    final value = _value(name);
    if (value == null) {
      throw StateError('$name is not set; run scenarios with `just e2e`');
    }
    return value;
  }

  /// The variable of the process's environment, which Dart leaves out of
  /// [Platform.environment] on iOS, where simctl hands a scenario's settings
  /// to the app.
  static String? _getenv(String name) {
    final nameInC = name.toNativeUtf8();
    try {
      final value = _libcGetenv(nameInC);
      return value == nullptr ? null : value.toDartString();
    } finally {
      malloc.free(nameInC);
    }
  }

  static final _libcGetenv = DynamicLibrary.process()
      .lookupFunction<
        Pointer<Utf8> Function(Pointer<Utf8>),
        Pointer<Utf8> Function(Pointer<Utf8>)
      >('getenv');
}
