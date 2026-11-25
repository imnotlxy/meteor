// What this tests runs only on Linux, and the dbus package cannot
// authenticate on other hosts, where every test would wait out its timeout.

@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/linux_launcher_badge.dart';

void main() {
  late Directory socketDir;
  late DBusServer bus;
  late DBusClient launcher;
  late DBusClient appClient;
  late StreamController<DBusSignal> updates;
  late StreamIterator<DBusSignal> received;
  late LinuxLauncherBadge badge;

  setUp(() async {
    socketDir = await Directory.systemTemp.createTemp('meteor-dbus');
    bus = DBusServer();
    final address = await bus.listenAddress(DBusAddress.unix(dir: socketDir));
    launcher = DBusClient(address);
    appClient = DBusClient(address);
    updates = StreamController();
    DBusSignalStream(
      launcher,
      interface: 'com.canonical.Unity.LauncherEntry',
      name: 'Update',
    ).listen(updates.add);
    received = StreamIterator(updates.stream);
    // Answered after the subscription above, so it is in place by now.
    await launcher.getId();
    badge = LinuxLauncherBadge(connect: () => appClient);
  });

  tearDown(() async {
    await received.cancel();
    await launcher.close();
    await bus.close();
    await socketDir.delete(recursive: true);
  });

  Future<DBusSignal> nextUpdate() async {
    expect(await received.moveNext(), isTrue);
    return received.current;
  }

  test('sends the count for the desktop file', () async {
    await badge.show(3, description: '');

    final update = await nextUpdate();
    expect(update.signature, DBusSignature('sa{sv}'));
    expect(update.values[0].asString(), 'application://cc.lxy.meteor.desktop');
    expect(update.values[1].asStringVariantDict(), {
      'count': const DBusInt64(3),
      'count-visible': const DBusBoolean(true),
    });
  });

  test('hides the count at zero', () async {
    await badge.show(0, description: '');

    expect((await nextUpdate()).values[1].asStringVariantDict(), {
      'count': const DBusInt64(0),
      'count-visible': const DBusBoolean(false),
    });
  });

  test('sends the count again to a launcher that starts later', () async {
    await badge.show(3, description: '');
    await nextUpdate();
    await badge.show(5, description: '');
    await nextUpdate();

    await launcher.requestName('com.canonical.Unity');

    final update = await nextUpdate();
    expect(update.values[1].asStringVariantDict()['count'], const DBusInt64(5));
  });

  test('a session without a bus is no error', () async {
    final noBus = LinuxLauncherBadge(
      connect: () => DBusClient(DBusAddress.unix(path: '/nonexistent/bus')),
    );
    await noBus.show(1, description: '');
    await noBus.show(2, description: '');
  });

  test('a bus that went away is no error', () async {
    await badge.show(1, description: '');
    await nextUpdate();
    await appClient.close();

    await badge.show(2, description: '');
    await badge.show(3, description: '');
  });
}
