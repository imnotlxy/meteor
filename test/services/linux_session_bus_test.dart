// What this tests runs only on Linux, and the dbus package cannot
// authenticate on other hosts, where every test would wait out its timeout.

@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/linux_launcher_badge.dart';
import 'package:meteor/services/linux_notifications.dart';

import '../support/fake_notification_server.dart';
import '../support/private_dbus_daemon.dart';

const _roomA = '!a:localhost';
const _roomB = '!b:localhost';

/// The client only notices a closed connection through the event loop, and a
/// call made before that goes unanswered.
Future<void> _noticesClosure(DBusClient client) async {
  var closed = false;
  while (!closed) {
    unawaited(client.getId().then<void>((_) {}, onError: (_) => closed = true));
    await pumpEventQueue();
  }
}

/// Makes clients whose first call, the one that connects, is held back until
/// [release], as on a slow bus.
class _GatedClients {
  _GatedClients(this._address);

  final DBusAddress _address;
  Completer<void> _reached = Completer();
  Completer<void> _gate = Completer();
  late DBusClient last;

  Future<void> get reached => _reached.future;

  void release() => _gate.complete();

  /// Holds back the next client's first call too.
  void arm() {
    _reached = Completer();
    _gate = Completer();
  }

  DBusClient connect() => last = _GatedClient(_address, this);
}

class _GatedClient extends DBusClient {
  _GatedClient(super.address, this._clients);

  final _GatedClients _clients;

  @override
  Future<bool> nameHasOwner(String name) async {
    if (!_clients._reached.isCompleted) {
      _clients._reached.complete();
    }
    await _clients._gate.future;
    return super.nameHasOwner(name);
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

  group('notifications', () {
    late StreamController<String> openedRooms;
    late LinuxNotifications notifications;

    setUp(() async {
      openedRooms = StreamController.broadcast(sync: true);
      notifications = LinuxNotifications(connect: connect);
    });

    Future<void> start() => notifications.start(
      LinuxNotificationHandlers(onOpened: openedRooms.add),
    );

    Future<FakeNotificationServer> startServer() =>
        FakeNotificationServer.start(DBusClient(daemon.address));

    Future<void> show(String roomId, {String body = 'hello'}) =>
        notifications.show(
          roomId: roomId,
          title: 'Room',
          body: body,
          labels: const LinuxNotificationLabels(
            open: 'Open',
            markRead: 'Mark as read',
            reply: 'Reply',
            replyPlaceholder: 'Write a reply',
          ),
        );

    Future<void> expectClickOpens(
      FakeNotificationServer server,
      String roomId,
    ) async {
      final opened = openedRooms.stream.first;
      await server.click(server.received.last.id);
      expect(await opened, roomId);
    }

    test('reach a bus that starts after the app', () async {
      await start();
      await show(_roomA, body: 'nobody is there');

      await daemon.start();
      final server = await startServer();
      final arrived = server.arrivals.first;
      await show(_roomA, body: 'made it');
      await arrived;
      // Answered after the one above, so the app knows both IDs by now.
      await show(_roomB, body: 'connected by now');

      expect(
        [for (final sent in server.received) sent.body],
        ['made it', 'connected by now'],
      );
      await expectClickOpens(server, _roomB);
    });

    test('reach a bus that restarted, from the first one on', () async {
      await daemon.start();
      final before = await startServer();
      await start();
      await show(_roomA);
      expect(before.received, hasLength(1));

      await killBus();
      await daemon.start();
      final after = await startServer();
      await show(_roomA, body: 'reveals the restart');

      final sent = after.received.single;
      expect(sent.body, 'reveals the restart');
      expect(sent.replacesId, 0);

      await show(_roomA, body: 'replaces it');
      expect(after.received.last.replacesId, sent.id);
      await expectClickOpens(after, _roomA);
    });

    test('forget nothing across several restarts', () async {
      await daemon.start();
      await startServer();
      await start();
      await show(_roomA);

      for (var restart = 0; restart < 2; restart++) {
        await killBus();
        await show(_roomA, body: 'bus is away');
        await daemon.start();
        final server = await startServer();
        final arrived = server.arrivals.first;
        await show(_roomA, body: 'bus is back');
        await arrived;
        expect(
          [for (final sent in server.received) sent.body],
          ['bus is back'],
        );
      }
    });

    test('a call the bus took down ends with the next message', () async {
      await daemon.start();
      final before = await startServer();
      await start();
      before.replyGate = Completer();
      final unanswered = show(_roomA, body: 'on its way');
      await before.arrivals.first;

      await killBus();
      await daemon.start();
      final after = await startServer();
      final arrived = after.arrivals.first;
      await show(_roomA, body: 'queued behind it');

      await unanswered;
      expect((await arrived).body, 'queued behind it');
      expect(after.received.single.replacesId, 0);
    });

    test('a message for another room also ends such a call', () async {
      await daemon.start();
      final before = await startServer();
      await start();
      before.replyGate = Completer();
      final unanswered = show(_roomA);
      await before.arrivals.first;

      await killBus();
      await daemon.start();
      final after = await startServer();
      await show(_roomB, body: 'other room');

      await unanswered;
      expect(after.received.single.body, 'other room');
    });

    test('a room closed during the outage stays closed', () async {
      await daemon.start();
      final before = await startServer();
      await start();
      before.replyGate = Completer();
      final unanswered = show(_roomA);
      await before.arrivals.first;
      await show(_roomA, body: 'queued');

      await notifications.close(_roomA);
      await killBus();
      await daemon.start();
      final after = await startServer();
      await show(_roomB);
      await unanswered;

      expect([for (final sent in after.received) sent.body], ['hello']);
    });

    group('while the connection is being made', () {
      late _GatedClients gated;

      setUp(() async {
        await daemon.start();
        gated = _GatedClients(daemon.address);
        notifications = LinuxNotifications(connect: gated.connect);
      });

      test('every room gets its latest message once it is up', () async {
        final server = await startServer();
        final connected = start();
        await gated.reached;

        await show(_roomA, body: 'outdated');
        await show(_roomA, body: 'latest');
        await show(_roomB, body: 'other room');
        final arrived = server.arrivals.take(2).toList();
        gated.release();
        await connected;
        await arrived;

        expect(
          {for (final sent in server.received) sent.body},
          {'latest', 'other room'},
        );
      });

      test('a closed room sends nothing', () async {
        final server = await startServer();
        final connected = start();
        await gated.reached;

        await show(_roomA, body: 'read by now');
        await show(_roomB, body: 'still unread');
        await notifications.close(_roomA);
        final arrived = server.arrivals.first;
        gated.release();
        await connected;
        await arrived;

        expect(
          [for (final sent in server.received) sent.body],
          ['still unread'],
        );
      });

      test('signing out sends nothing', () async {
        final server = await startServer();
        final connected = start();
        await gated.reached;

        await show(_roomA, body: 'last account');
        await notifications.closeAll();
        gated.release();
        await connected;
        await show(_roomB, body: 'next account');

        expect(
          [for (final sent in server.received) sent.body],
          ['next account'],
        );
      });

      test('a failed connection takes what waited for it along', () async {
        await daemon.kill();
        final connected = start();
        await gated.reached;
        await show(_roomA, body: 'out of date');
        gated.release();
        await connected;

        await daemon.start();
        final server = await startServer();
        final arrived = server.arrivals.first;
        await show(_roomB, body: 'current');
        await arrived;
        await pumpEventQueue();

        expect([for (final sent in server.received) sent.body], ['current']);
      });

      test('signing out during a reconnection sends nothing', () async {
        await startServer();
        gated.release();
        await start();
        final client = gated.last;
        gated.arm();

        await daemon.kill();
        await _noticesClosure(client);
        await daemon.start();
        final server = await startServer();
        final shown = show(_roomA, body: 'last account');
        await gated.reached;
        await notifications.closeAll();
        gated.release();
        await shown;
        await show(_roomB, body: 'next account');

        expect(
          [for (final sent in server.received) sent.body],
          ['next account'],
        );
      });
    });

    test('nothing waits for a peer that accepts and never answers', () async {
      final socketPath = '${socketDir.path}/silent';
      final silentPeer = await ServerSocket.bind(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      );
      addTearDown(silentPeer.close);
      final accepted = silentPeer.first;
      final silent = LinuxNotifications(
        connect: () => DBusClient(DBusAddress.unix(path: socketPath)),
      );

      unawaited(
        silent.start(LinuxNotificationHandlers(onOpened: openedRooms.add)),
      );
      await accepted;
      await silent.show(
        roomId: _roomA,
        title: 'Room',
        body: 'dropped',
        labels: const LinuxNotificationLabels(
          open: 'Open',
          markRead: 'Mark as read',
          reply: 'Reply',
          replyPlaceholder: 'Write a reply',
        ),
      );
      await silent.close(_roomA);
      await silent.closeAll();
    });
  });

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
