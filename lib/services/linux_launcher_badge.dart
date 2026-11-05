import 'dart:async';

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
///
/// A count that finds no bus is kept, so the next one to get through says
/// what is true by then.
class LinuxLauncherBadge implements AppIconBadge {
  LinuxLauncherBadge({DBusClient Function()? connect}) {
    _bus = LinuxSessionBus(
      probedName: _launcherName,
      onConnected: _watchLauncher,
      connect: connect,
    );
  }

  static const _launcherName = 'com.canonical.Unity';
  static const _interface = 'com.canonical.Unity.LauncherEntry';
  static const _appUri = 'application://cc.lxy.meteor.desktop';
  static final _path = DBusObjectPath('/cc/lxy/meteor/LauncherEntry');

  late final LinuxSessionBus _bus;
  int _count = 0;

  Future<void> _watchLauncher(DBusClient client) async {
    _bus.listen(
      client.nameOwnerChanged.where(
        (change) => change.name == _launcherName && change.newOwner != null,
      ),
      (_) => unawaited(_bus.run(_sendCount)),
    );
  }

  @override
  bool get isSetByPushes => false;

  @override
  Future<void> show(int count, {required String description}) async {
    _count = count;
    await _bus.run(_sendCount);
  }

  Future<void> _sendCount(DBusClient client) => client.emitSignal(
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
}
