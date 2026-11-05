import 'dart:convert';
import 'dart:io';

import 'package:dbus/dbus.dart';

/// A real `dbus-daemon` on a socket of the test's own, which can be killed and
/// started again at the same address like a session bus that restarts.
class PrivateDBusDaemon {
  PrivateDBusDaemon(String socketPath)
    : _socketPath = socketPath,
      address = DBusAddress.unix(path: socketPath);

  final String _socketPath;
  final DBusAddress address;
  Process? _process;

  /// Returns once the bus takes connections, which it announces by printing
  /// its address.
  Future<void> start() async {
    final process = await Process.start('dbus-daemon', [
      '--session',
      '--nofork',
      '--print-address',
      '--address=unix:path=$_socketPath',
    ]);
    _process = process;
    await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
  }

  Future<void> kill() async {
    final process = _process;
    _process = null;
    if (process != null) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
  }
}
