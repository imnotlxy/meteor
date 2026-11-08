// livekit_client asks connectivity_plus about the network before every
// connection to the SFU, and on Linux connectivity_plus asks NetworkManager on
// the system bus. Many machines can't answer that: a Flatpak without a talk
// permission for it has no system bus, and hosts on systemd-networkd, iwd or
// connman have no NetworkManager on it. Without a bus the question never gets
// an answer, because nm's connect fails inside a signal stream's onListen and
// the error goes unhandled while its future stays pending, so Room.connect
// hangs. Without NetworkManager it fails, and so does the call.
//
// The network type only goes to the SFU as a hint, and livekit_client treats
// anything but `none` as online, so not knowing it must not keep a call from
// connecting.
import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:dbus/dbus.dart';

const _networkManagerName = 'org.freedesktop.NetworkManager';

/// Whether NetworkManager owns its name on the bus [connect] opens, false if
/// that bus can't be reached either. Unlike nm, a fresh client's first call
/// reports a bus it can't connect to as an error instead of waiting forever.
Future<bool> networkManagerOnBus(DBusClient Function() connect) async {
  final bus = connect();
  try {
    return await bus.nameHasOwner(_networkManagerName);
  } on Exception {
    return false;
  } finally {
    await bus.close();
  }
}

/// A [ConnectivityPlatform] that asks [_networkManager], connectivity_plus's
/// Linux implementation, only while NetworkManager is on the system bus, and
/// otherwise reports [ConnectivityResult.other]: connected, in an unknown way.
class NetworkManagerTolerantConnectivity extends ConnectivityPlatform {
  NetworkManagerTolerantConnectivity(
    this._networkManager, {
    Future<bool> Function()? networkManagerPresent,
  }) : _networkManagerPresent =
           networkManagerPresent ??
           (() => networkManagerOnBus(DBusClient.system));

  final ConnectivityPlatform _networkManager;
  final Future<bool> Function() _networkManagerPresent;

  static const _unknown = [ConnectivityResult.other];

  /// Puts itself in front of connectivity_plus's Linux implementation, if
  /// that is the one registered; calling it again changes nothing.
  static void install() {
    final current = ConnectivityPlatform.instance;
    if (current is ConnectivityPlusLinuxPlugin) {
      ConnectivityPlatform.instance = NetworkManagerTolerantConnectivity(
        current,
      );
    }
  }

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async {
    if (!await _networkManagerPresent()) return _unknown;
    try {
      return await _networkManager.checkConnectivity();
    } on Exception {
      // NetworkManager is there but won't answer, such as when a policy
      // keeps this process from talking to it.
      return _unknown;
    }
  }

  /// Follows NetworkManager's changes when it is there; otherwise there are
  /// none to tell of. connectivity_plus sets its subscription up in an async
  /// onListen and rethrows what fails there instead of adding it to the
  /// stream, so the subscription is made in a zone of its own that catches
  /// that, and the stream then tells of an unknown connection and ends.
  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged {
    StreamSubscription<List<ConnectivityResult>>? followed;
    var cancelled = false;
    late final StreamController<List<ConnectivityResult>> changes;

    void giveUp() {
      if (changes.isClosed) return;
      changes.add(_unknown);
      unawaited(changes.close());
      unawaited(followed?.cancel());
    }

    Future<void> follow() async {
      if (!await _networkManagerPresent()) {
        await changes.close();
        return;
      }
      if (cancelled) return;
      runZonedGuarded(() {
        followed = _networkManager.onConnectivityChanged.listen(
          changes.add,
          onError: (Object _) => giveUp(),
          onDone: changes.close,
        );
      }, (_, _) => giveUp());
    }

    changes = StreamController(
      onListen: follow,
      onCancel: () async {
        cancelled = true;
        await followed?.cancel();
      },
    );
    return changes.stream;
  }
}
