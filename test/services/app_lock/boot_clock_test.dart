import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_lock/boot_clock.dart';

void main() {
  test('the system this runs on has the clock', () {
    final first = readBootClock();
    final second = readBootClock();

    expect(first, isNotNull);
    expect(second! >= first!, isTrue);
  });

  test('it is the time since the device started, sleep included', () {
    final uptime = File('/proc/uptime').readAsStringSync().split(' ').first;
    final expected = Duration(
      milliseconds: (double.parse(uptime) * 1000).round(),
    );

    final difference = readBootClock()! - expected;

    expect(difference.abs(), lessThan(const Duration(seconds: 5)));
  }, skip: !Platform.isLinux);
}
