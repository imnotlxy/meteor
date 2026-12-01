import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/linux_launcher_badge.dart';

import '../support/private_dbus_daemon.dart';

/// The client only notices a closed connection through the event loop, and a
/// call made before that goes unanswered.
Future<void> _noticesClosure(DBusClient client) async {
  var closed = false;
  while (!closed) {
    unawaited(client.getId().then<void>((_) {}, onError: (_) => closed = true));
    await pumpEventQueue();
  }
}

void main() {
  late Directory socketDir;
  late PrivateDBusDaemon daemon;
  late DBusClient? appClient;

  setUp(() async {
    socketDir = await Directory.systemTemp.createTemp('meteor-dbus');
    daemon = PrivateDBusDaemon('${socketDir.path}/bus');
    appClient = null;
  });

  tearDown(() async {
    await daemon.kill();
    await socketDir.delete(recursive: true);
  });

  DBusClient connect() => appClient = DBusClient(daemon.address);

  Future<void> killBus() async {
    await daemon.kill();
    await _noticesClosure(appClient!);
  }

  group('launcher badge', () {
    late LinuxLauncherBadge badge;

    setUp(() {
      badge = LinuxLauncherBadge(connect: connect);
    });

    /// Returns the counts of `Update` signals as they arrive on the bus.
    Future<StreamIterator<int>> watchCounts() async {
      final launcher = DBusClient(daemon.address);
      final counts = StreamController<int>();
      DBusSignalStream(
        launcher,
        interface: 'com.canonical.Unity.LauncherEntry',
        name: 'Update',
      ).listen(
        (update) => counts.add(
          update.values[1].asStringVariantDict()['count']!.asInt64(),
        ),
      );
      // Answered after the subscription above, so it is in place by now.
      await launcher.getId();
      return StreamIterator(counts.stream);
    }

    Future<int> next(StreamIterator<int> counts) async {
      expect(await counts.moveNext(), isTrue);
      return counts.current;
    }

    test('reaches a bus that starts after the app', () async {
      await badge.show(3, description: '');

      await daemon.start();
      final counts = await watchCounts();
      await badge.show(4, description: '');

      expect(await next(counts), 4);
    });

    test('sends the count again on a bus that restarted', () async {
      await daemon.start();
      final before = await watchCounts();
      await badge.show(3, description: '');
      expect(await next(before), 3);

      await killBus();
      await badge.show(4, description: '');
      await daemon.start();
      final after = await watchCounts();
      await badge.show(5, description: '');

      expect(await next(after), 5);
    });

    test('says the latest count when the connection comes up', () async {
      await daemon.start();
      final counts = await watchCounts();

      final first = badge.show(1, description: '');
      final second = badge.show(2, description: '');
      await Future.wait([first, second]);
      await badge.show(3, description: '');

      expect(await next(counts), 2);
      expect(await next(counts), 3);
    });

    test('a launcher starting on the new bus gets the count', () async {
      await daemon.start();
      await badge.show(3, description: '');

      await killBus();
      await daemon.start();
      final counts = await watchCounts();
      await badge.show(5, description: '');
      expect(await next(counts), 5);

      await DBusClient(daemon.address).requestName('com.canonical.Unity');

      expect(await next(counts), 5);
    });
  });
}
