// Ties the app to the libwebrtc `just libwebrtc` builds: what the app looks
// up is what the build has to export, and the built library is run against
// a portal the test plays and against a headless desktop.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _skipped = 77;

void main() {
  test('the build has to export every function the app looks up', () {
    final exports = File('tool/libwebrtc/exports.txt')
        .readAsLinesSync()
        .toSet();
    final lookedUp = {
      for (final name in ['camera_portal.dart', 'screen_cast_portal.dart'])
        for (final match in RegExp(
          r"'(meteor_\w+)'",
        ).allMatches(File('lib/services/call/$name').readAsStringSync()))
          match[1]!,
    };

    expect(lookedUp, isNotEmpty);
    expect(exports, lookedUp);
  });

  /// Runs a script that exits with [_skipped] where it cannot run.
  Future<void> passes(String script) async {
    final run = await Process.run(script, const []);
    if (run.exitCode == _skipped) {
      markTestSkipped((run.stdout as String).trim());
      return;
    }
    expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
  }

  const linuxOnly = 'the library is built on Linux only';

  test(
    'the app bundles only the archive its build describes',
    () => passes('tool/libwebrtc/test/gate.py'),
    skip: Platform.isLinux ? null : linuxOnly,
  );

  test(
    'the build takes the SDK of its branch at any commit',
    () => passes('tool/libwebrtc/test/sdk.py'),
    skip: Platform.isLinux ? null : linuxOnly,
  );

  test(
    'a desktop capture tells only of itself, and nothing once stopped',
    () => passes('tool/libwebrtc/test/notifications.py'),
    skip: Platform.isLinux ? null : linuxOnly,
  );

  test(
    'the built library answers the portal',
    () => passes('tool/libwebrtc/test/run.py'),
    skip: Platform.isLinux ? null : linuxOnly,
    // run.py tells of a check that never ends.
    timeout: Timeout.none,
  );

  test(
    'the built library captures cameras and screens of a desktop',
    () => passes('tool/libwebrtc/test/desktop.py'),
    skip: Platform.isLinux ? null : linuxOnly,
    // desktop.py tells of a check that never ends.
    timeout: Timeout.none,
  );
}
