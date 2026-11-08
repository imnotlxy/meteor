import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The Windows runner flashes the taskbar button only until the window comes
/// forward, and stops it when the call stops ringing, so that a call that
/// rang while the user was away leaves no flashing button behind.
void main() {
  final source = File('windows/runner/window_attention.cpp').readAsStringSync();

  String body(String method) {
    final start = source.indexOf('void WindowAttention::$method()');
    expect(start, isNot(-1), reason: method);
    return source.substring(start, source.indexOf('\n}\n', start));
  }

  test('asking for attention flashes until the window is in front', () {
    expect(body('Request'), contains('FLASHW_TIMERNOFG'));
    expect(body('Request'), contains('GetForegroundWindow'));
  });

  test('taking it back stops the flash', () {
    expect(body('Clear'), contains('FLASHW_STOP'));
  });

  test('the runner answers the channel the Linux runner does', () {
    expect(source, contains('"cc.lxy.meteor/window_attention"'));
    for (final method in ['request', 'clear', 'present']) {
      expect(source, contains('method == "$method"'));
    }
  });
}
