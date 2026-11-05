import 'dart:convert';
import 'dart:io';

/// Counts `Notify` calls on the session bus, including those that no server
/// is there to receive, which only a bus monitor gets to see.
class NotifyWatch {
  NotifyWatch._(this._monitor);

  final Process _monitor;
  int calls = 0;

  /// Returns once the monitor is attached, which it announces with the
  /// signal of losing its bus name before anything else.
  static Future<NotifyWatch> start() async {
    final monitor = await Process.start('dbus-monitor', [
      '--session',
      "type='method_call',interface='org.freedesktop.Notifications',"
          "member='Notify'",
    ]);
    final watch = NotifyWatch._(monitor);
    final lines = monitor.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .asBroadcastStream();
    final attached = lines.first;
    lines.listen((line) {
      if (line.contains('member=Notify')) {
        watch.calls++;
      }
    });
    await attached;
    return watch;
  }

  void stop() => _monitor.kill();
}
