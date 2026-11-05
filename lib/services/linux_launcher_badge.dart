import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:meteor/services/app_icon_badge.dart';
import 'package:meteor/services/linux_session_bus.dart';

/// The launcher badge of the Unity LauncherEntry API, which Dash to Dock, KDE
/// and others implement: an `Update` signal for whoever listens.
///
/// A signal reaches only those listening at that moment, so the count is sent
/// again when a launcher takes the API's bus name, as one starting after the
/// app does. Inside Flatpak, seeing that takes `--talk-name` on the name;
/// the signal itself passes the bus proxy without any permission.
class LinuxLauncherBadge implements AppIconBadge {
  LinuxLauncherBadge({DBusClient Function()? connect})
    : _connect = connect ?? DBusClient.session;

  static const _launcherName = 'com.canonical.Unity';
  static const _interface = 'com.canonical.Unity.LauncherEntry';
  static const _appUri = 'application://cc.lxy.meteor.desktop';
  static final _path = DBusObjectPath('/cc/lxy/meteor/LauncherEntry');

  final DBusClient Function() _connect;
  DBusClient? _client;
  late final Future<void> _connected = tolerateMissingSessionBus(_start);
  int _count = 0;

  Future<void> _start() async {
    final client = _connect();
    // A signal subscription connects in the background, where a failure could
    // not be caught, so the connection has to be made here first.
    await client.nameHasOwner(_launcherName);
    client.nameOwnerChanged
        .where(
          (change) => change.name == _launcherName && change.newOwner != null,
        )
        .listen((_) => unawaited(_sendCount()));
    _client = client;
  }

  @override
  bool get isSetByPushes => false;

  @override
  Future<void> show(int count, {required String description}) async {
    _count = count;
    await _connected;
    await _sendCount();
  }

  Future<void> _sendCount() async {
    final client = _client;
    if (client == null) {
      return;
    }
    try {
      await client.emitSignal(
        path: _path,
        interface: _interface,
        name: 'Update',
        values: [
          const DBusString(_appUri),
          DBusDict.stringVariant({
            'count': DBusInt64(_count),
            'count-visible': DBusBoolean(_count > 0),
          }),
        ],
      );
    } on DBusClosedException {
      _client = null;
    } on IOException {
      _client = null;
    }
  }
}
