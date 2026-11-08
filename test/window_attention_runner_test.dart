import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The Linux runner asks for the window's attention only in ways it can take
/// back once a call stops ringing. Presenting the window without the token
/// of what the user did is, on Wayland, a request for attention that only
/// focusing the window ends, so the window is presented only on the user's
/// activation of a notification.
void main() {
  test('the runner presents the window only for the user', () {
    final source = File('linux/runner/window_attention.cc').readAsStringSync();
    final functionHeader = RegExp(
      r'^[A-Za-z_][\w*\s]*\b(\w+)\(',
      multiLine: true,
    );
    final callers = [
      for (final call in RegExp(r'\bgtk_window_present\(').allMatches(source))
        functionHeader
            .allMatches(source.substring(0, call.start))
            .last
            .group(1),
    ];
    expect(callers, ['present']);
  });
}
