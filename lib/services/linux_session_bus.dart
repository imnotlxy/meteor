import 'dart:io';

import 'package:dbus/dbus.dart';

/// Runs [connect], which makes the first calls of a new session bus client.
///
/// Desktop integration is a convenience, so a session without a usable bus
/// ends [connect] quietly and the feature stays off for the run.
Future<void> tolerateMissingSessionBus(Future<void> Function() connect) async {
  try {
    await connect();
  } on IOException {
    return;
  } on DBusMethodResponseException {
    return;
  } on FormatException {
    return;
  } on String {
    // How the dbus package reports an address it cannot connect to.
    return;
  }
}
