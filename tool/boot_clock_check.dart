import 'dart:io';

import 'package:meteor/services/app_lock/boot_clock.dart';

/// Tries the clock the app lock measures time away with on the system this
/// runs on, for those `flutter test` does not run on:
///   dart run tool/boot_clock_check.dart
/// Fails when the clock gives no reading, stands still, or is far from what
/// the system itself says about how long it has been up.
Future<void> main() async {
  final first = readBootClock();
  if (first == null) {
    _fail('no reading');
  }
  // Not a wait for anything: the check is that the clock moves meanwhile.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  final second = readBootClock()!;
  final moved = second - first;
  if (moved < const Duration(milliseconds: 150) ||
      moved > const Duration(seconds: 5)) {
    _fail('moved by $moved in 200 ms');
  }
  final system = await _systemUptime();
  stdout.writeln('boot clock: $second, system: ${system ?? 'not asked'}');
  if (system != null && (system - second).abs() > const Duration(minutes: 1)) {
    _fail('the system says it has been up for $system');
  }
}

Never _fail(String message) {
  stderr.writeln('FAIL boot clock: $message');
  exit(1);
}

Future<Duration?> _systemUptime() async {
  if (Platform.isLinux) {
    final seconds = File('/proc/uptime').readAsStringSync().split(' ').first;
    return Duration(milliseconds: (double.parse(seconds) * 1000).round());
  }
  if (Platform.isMacOS) {
    final result = await Process.run('sysctl', ['-n', 'kern.boottime']);
    final match = RegExp(r'sec = (\d+)').firstMatch(result.stdout as String);
    if (match == null) {
      return null;
    }
    final booted = DateTime.fromMillisecondsSinceEpoch(
      int.parse(match.group(1)!) * 1000,
    );
    return DateTime.now().difference(booted);
  }
  return null;
}
