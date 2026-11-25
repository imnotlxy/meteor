// What this tests runs only on Linux, and the dbus package cannot
// authenticate on other hosts, where every test would wait out its timeout.

@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/network_manager_connectivity.dart';
import 'package:nm/nm.dart';

/// NetworkManager's root object, as nm reads it: the object manager at
/// /org/freedesktop and the manager object below it.
class _FakeNetworkManager extends DBusObject {
  _FakeNetworkManager()
    : super(DBusObjectPath('/org/freedesktop'), isObjectManager: true);
}

class _FakeManagerObject extends DBusObject {
  _FakeManagerObject(this.connectivity)
    : super(DBusObjectPath('/org/freedesktop/NetworkManager'));

  /// NetworkManager's NMConnectivityState: 1 is none, 4 full.
  int connectivity;

  Future<void> changeConnectivity(int connectivity) {
    this.connectivity = connectivity;
    return emitPropertiesChanged(
      'org.freedesktop.NetworkManager',
      changedProperties: {'Connectivity': DBusUint32(connectivity)},
    );
  }

  @override
  Map<String, Map<String, DBusValue>> get interfacesAndProperties => {
    'org.freedesktop.NetworkManager': {
      'Connectivity': DBusUint32(connectivity),
      'PrimaryConnectionType': const DBusString('802-11-wireless'),
    },
  };
}

void main() {
  late Directory dir;
  late DBusServer server;
  late DBusAddress address;
  final clients = <DBusClient>[];

  DBusClient connect() => DBusClient(address);

  /// connectivity_plus's own Linux implementation, on the test's bus.
  ConnectivityPlusLinuxPlugin linuxPlugin() =>
      ConnectivityPlusLinuxPlugin()
        ..createClient = () => NetworkManagerClient(bus: connect());

  /// Has a client own NetworkManager's name, exporting its objects with
  /// [connectivity] unless that is null.
  Future<_FakeManagerObject?> ownNetworkManagerName({
    int? connectivity = 4,
  }) async {
    final client = DBusClient(address);
    clients.add(client);
    _FakeManagerObject? manager;
    if (connectivity != null) {
      manager = _FakeManagerObject(connectivity);
      await client.registerObject(_FakeNetworkManager());
      await client.registerObject(manager);
    }
    await client.requestName('org.freedesktop.NetworkManager');
    return manager;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('meteor-nm-');
    server = DBusServer();
    address = await server.listenAddress(
      DBusAddress.unix(path: '${dir.path}/bus'),
    );
  });

  tearDown(() async {
    for (final client in clients) {
      await client.close();
    }
    clients.clear();
    await server.close();
    await dir.delete(recursive: true);
  });

  group('networkManagerOnBus', () {
    test('is false where there is no bus', () async {
      final missing = DBusAddress.unix(path: '${dir.path}/no-bus');
      expect(await networkManagerOnBus(() => DBusClient(missing)), isFalse);
    });

    test('is false on a bus without NetworkManager', () async {
      expect(await networkManagerOnBus(connect), isFalse);
    });

    test('is true once NetworkManager owns its name', () async {
      await ownNetworkManagerName();
      expect(await networkManagerOnBus(connect), isTrue);
    });
  });

  group('checkConnectivity', () {
    test('reports an unknown connection where there is no bus', () async {
      final missing = DBusAddress.unix(path: '${dir.path}/no-bus');
      final connectivity = NetworkManagerTolerantConnectivity(
        ConnectivityPlusLinuxPlugin()
          ..createClient = () => NetworkManagerClient(bus: DBusClient(missing)),
        networkManagerPresent: () =>
            networkManagerOnBus(() => DBusClient(missing)),
      );
      expect(await connectivity.checkConnectivity(), [
        ConnectivityResult.other,
      ]);
    });

    test(
      'reports an unknown connection on a bus without NetworkManager',
      () async {
        final connectivity = NetworkManagerTolerantConnectivity(
          linuxPlugin(),
          networkManagerPresent: () => networkManagerOnBus(connect),
        );
        expect(await connectivity.checkConnectivity(), [
          ConnectivityResult.other,
        ]);
      },
    );

    test(
      'reports an unknown connection when NetworkManager does not answer',
      () async {
        await ownNetworkManagerName(connectivity: null);
        final connectivity = NetworkManagerTolerantConnectivity(
          linuxPlugin(),
          networkManagerPresent: () => networkManagerOnBus(connect),
        );
        expect(await connectivity.checkConnectivity(), [
          ConnectivityResult.other,
        ]);
      },
    );

    test('passes on that NetworkManager has no connection', () async {
      await ownNetworkManagerName(connectivity: 1);
      final connectivity = NetworkManagerTolerantConnectivity(
        linuxPlugin(),
        networkManagerPresent: () => networkManagerOnBus(connect),
      );
      expect(await connectivity.checkConnectivity(), [ConnectivityResult.none]);
    });

    test('asks NetworkManager when it is there', () async {
      await ownNetworkManagerName();
      final connectivity = NetworkManagerTolerantConnectivity(
        linuxPlugin(),
        networkManagerPresent: () => networkManagerOnBus(connect),
      );
      expect(await connectivity.checkConnectivity(), [ConnectivityResult.wifi]);
    });
  });

  group('onConnectivityChanged', () {
    test('ends without events on a bus without NetworkManager', () async {
      final connectivity = NetworkManagerTolerantConnectivity(
        linuxPlugin(),
        networkManagerPresent: () => networkManagerOnBus(connect),
      );
      expect(await connectivity.onConnectivityChanged.toList(), isEmpty);
    });

    test('follows NetworkManager when it is there', () async {
      await ownNetworkManagerName();
      final connectivity = NetworkManagerTolerantConnectivity(
        linuxPlugin(),
        networkManagerPresent: () => networkManagerOnBus(connect),
      );
      expect(await connectivity.onConnectivityChanged.first, [
        ConnectivityResult.wifi,
      ]);
    });

    test('tells of an unknown connection and ends when NetworkManager does not '
        'answer, with nothing left uncaught', () async {
      await ownNetworkManagerName(connectivity: null);
      final connectivity = NetworkManagerTolerantConnectivity(
        linuxPlugin(),
        networkManagerPresent: () => networkManagerOnBus(connect),
      );
      final uncaught = <Object>[];
      final events = Completer<List<List<ConnectivityResult>>>();
      runZonedGuarded(
        () => connectivity.onConnectivityChanged.toList().then(events.complete),
        (error, _) {
          uncaught.add(error);
          if (!events.isCompleted) events.completeError(error);
        },
      );

      expect(await events.future, [
        [ConnectivityResult.other],
      ]);
      expect(uncaught, isEmpty);
    });

    test('tells of NetworkManager losing its connection', () async {
      final manager = (await ownNetworkManagerName())!;
      final connectivity = NetworkManagerTolerantConnectivity(
        linuxPlugin(),
        networkManagerPresent: () => networkManagerOnBus(connect),
      );
      final events = StreamIterator(connectivity.onConnectivityChanged);
      addTearDown(events.cancel);

      expect(await events.moveNext(), isTrue);
      expect(events.current, [ConnectivityResult.wifi]);
      await manager.changeConnectivity(1);
      expect(await events.moveNext(), isTrue);
      expect(events.current, [ConnectivityResult.none]);
    });
  });

  group('install', () {
    late ConnectivityPlatform original;
    setUp(() => original = ConnectivityPlatform.instance);
    tearDown(() => ConnectivityPlatform.instance = original);

    test('wraps the Linux implementation once', () {
      final linux = ConnectivityPlusLinuxPlugin();
      ConnectivityPlatform.instance = linux;

      NetworkManagerTolerantConnectivity.install();
      final installed = ConnectivityPlatform.instance;
      NetworkManagerTolerantConnectivity.install();

      expect(installed, isA<NetworkManagerTolerantConnectivity>());
      expect(ConnectivityPlatform.instance, same(installed));
    });

    test('leaves other platforms alone', () {
      NetworkManagerTolerantConnectivity.install();

      expect(ConnectivityPlatform.instance, same(original));
    });
  });
}
