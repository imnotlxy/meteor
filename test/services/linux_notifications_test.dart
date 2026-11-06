import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/linux_notifications.dart';
import 'package:meteor/services/notification_avatar.dart';

import '../support/fake_notification_server.dart';

const _roomA = '!a:localhost';
const _roomB = '!b:localhost';

void main() {
  late Directory socketDir;
  late DBusServer bus;
  late DBusAddress address;
  late List<String> openedRooms;
  late DBusClient client;
  late LinuxNotifications notifications;

  setUp(() async {
    socketDir = await Directory.systemTemp.createTemp('meteor-dbus');
    bus = DBusServer();
    address = await bus.listenAddress(DBusAddress.unix(dir: socketDir));
    openedRooms = [];
    client = DBusClient(address);
    notifications = LinuxNotifications(connect: () => client);
  });

  tearDown(() async {
    await bus.close();
    await socketDir.delete(recursive: true);
  });

  Future<FakeNotificationServer> startServer() =>
      FakeNotificationServer.start(DBusClient(address));

  /// Runs [emit] and returns once `NotificationClosed`, its last signal, has
  /// reached [notifications], which subscribed to it first.
  Future<void> delivered(Future<void> Function() emit) async {
    final closed = DBusSignalStream(client, name: 'NotificationClosed').first;
    // Answered after the subscription above, so it is in place by now.
    await client.getId();
    await emit();
    await closed;
    await pumpEventQueue();
  }

  /// The client only notices a closed connection through the event loop, and
  /// a call made before that goes unanswered.
  Future<void> clientNoticesClosure() async {
    var closed = false;
    while (!closed) {
      unawaited(
        client.getId().then<void>((_) {}, onError: (_) => closed = true),
      );
      await pumpEventQueue();
    }
  }

  /// Replaces [server] by a new process that counts IDs from the start, and
  /// returns once [notifications] knows.
  Future<FakeNotificationServer> restart(
    FakeNotificationServer server, {
    Future<void> Function()? leave,
  }) async {
    final restarted = client.nameOwnerChanged.firstWhere(
      (change) =>
          change.name == 'org.freedesktop.Notifications' &&
          change.newOwner != null,
    );
    await client.getId();
    await (leave ?? server.stop)();
    final next = await startServer();
    await restarted;
    await pumpEventQueue();
    return next;
  }

  Future<void> show(
    String roomId, {
    String body = 'hello',
    PreparedNotificationAvatar? image,
  }) => notifications.show(
    roomId: roomId,
    title: 'Room',
    body: body,
    labels: const LinuxNotificationLabels(
      open: '打开',
      markRead: 'Mark as read',
      reply: 'Reply',
      replyPlaceholder: 'Write a reply',
    ),
    image: image,
  );

  group('with a notification server', () {
    late FakeNotificationServer server;

    setUp(() async {
      server = await startServer();
      await notifications.start(
        LinuxNotificationHandlers(onOpened: openedRooms.add),
      );
    });

    test('identifies the app and the kind of notification', () async {
      await show(_roomA, body: 'hi there');

      final sent = server.received.single;
      expect(sent.appName, 'Meteor');
      expect(sent.appIcon, 'cc.lxy.meteor');
      expect(sent.summary, 'Room');
      expect(sent.body, 'hi there');
      expect(sent.actions, ['default', '打开', 'mark-read', 'Mark as read']);
      expect(sent.expireTimeout, -1);
      expect(sent.hints, {
        'desktop-entry': const DBusString('cc.lxy.meteor'),
        'category': const DBusString('im.received'),
      });
    });

    test('sends an image as raw RGBA rows', () async {
      final pixels = Uint8List.fromList(List.generate(2 * 3 * 4, (i) => i));
      await show(
        _roomA,
        image: PreparedNotificationAvatar(
          width: 2,
          height: 3,
          rgbaBytes: pixels,
          pngBytes: Uint8List(0),
        ),
      );

      final image = server.received.single.hints['image-data']!;
      expect(image.signature, DBusSignature('(iiibiiay)'));
      expect(image.asStruct(), [
        const DBusInt32(2),
        const DBusInt32(3),
        const DBusInt32(8),
        const DBusBoolean(true),
        const DBusInt32(8),
        const DBusInt32(4),
        DBusArray.byte(pixels),
      ]);
    });

    test('a new message replaces the one of the same room only', () async {
      await show(_roomA);
      await show(_roomB);
      await show(_roomA);

      final [first, other, second] = server.received;
      expect(first.replacesId, 0);
      expect(other.replacesId, 0);
      expect(second.replacesId, first.id);
    });

    test('does not replace a notification that is gone', () async {
      await show(_roomA);
      await delivered(() => server.expire(server.received.single.id));
      await show(_roomA);

      expect(server.received.last.replacesId, 0);
    });

    test('a click opens the room of that notification', () async {
      await show(_roomA);
      await show(_roomB);

      await delivered(() => server.click(server.received.last.id));

      expect(openedRooms, [_roomB]);
    });

    test('ignores clicks on notifications of other apps', () async {
      await show(_roomA);

      await delivered(() => server.click(server.received.single.id + 1));

      expect(openedRooms, isEmpty);
    });

    test('a restarted server reusing an ID opens the right room', () async {
      await show(_roomA);
      final oldId = server.received.single.id;

      server = await restart(server);
      await show(_roomB);
      final newNotification = server.received.single;
      expect(newNotification.id, oldId);
      expect(newNotification.replacesId, 0);

      await delivered(() => server.click(newNotification.id));
      expect(openedRooms, [_roomB]);
    });

    test('never replaces an ID of the server before a restart', () async {
      await show(_roomA);

      server = await restart(server);
      await show(_roomA);

      expect(server.received.single.replacesId, 0);
    });

    test('drops the answer of a server that has gone', () async {
      server.replyGate = Completer();
      final shown = show(_roomA);
      final sent = await server.arrivals.first;

      final next = await restart(server, leave: server.resign);
      server.replyGate!.complete();
      await shown;

      await show(_roomA);
      expect(next.received.single.replacesId, 0);
      expect(next.closedIds, isEmpty);
      expect(next.received.single.id, sent.id);
    });

    test('ignores signals of anyone but the server', () async {
      await show(_roomA);
      final impostor = FakeNotificationServer.impostor(DBusClient(address));
      await impostor.register();

      await delivered(() async {
        await impostor.click(server.received.single.id);
        await server.expire(server.received.single.id);
      });

      expect(openedRooms, isEmpty);
    });

    test('a later message waits for the ID of the one on its way', () async {
      server.replyGate = Completer();
      final first = show(_roomA, body: 'first');
      await server.arrivals.first;

      await show(_roomA, body: 'second');
      await show(_roomA, body: 'third');
      final latest = server.arrivals.first;
      expect(server.received, hasLength(1));
      server.replyGate!.complete();
      await first;
      await latest;

      expect(
        [for (final sent in server.received) sent.body],
        ['first', 'third'],
      );
      expect(server.received.last.replacesId, server.received.first.id);
    });

    test('a room closed before the answer does not stay up', () async {
      server.replyGate = Completer();
      final shown = show(_roomA);
      final sent = await server.arrivals.first;

      await notifications.close(_roomA);
      await delivered(() => server.click(sent.id));
      final closed = server.closes.first;
      server.replyGate!.complete();
      await shown;

      expect(await closed, sent.id);
      expect(openedRooms, isEmpty);
    });

    test('closes a room, or all rooms, it has a notification for', () async {
      await show(_roomA);
      await show(_roomB);
      final [idA, idB] = [for (final sent in server.received) sent.id];

      await notifications.close(_roomA);
      await notifications.close('!unknown:localhost');
      expect(server.closedIds, [idA]);

      await notifications.closeAll();
      expect(server.closedIds, [idA, idB]);
    });
  });

  group('on a bus without a notification server', () {
    setUp(
      () => notifications.start(
        LinuxNotificationHandlers(onOpened: openedRooms.add),
      ),
    );

    test('drops notifications without an error', () async {
      await show(_roomA);
      await notifications.close(_roomA);
      await notifications.closeAll();
    });

    test('uses a server that starts later', () async {
      await show(_roomA);

      final started = client.nameOwnerChanged.firstWhere(
        (change) => change.name == 'org.freedesktop.Notifications',
      );
      await client.getId();
      final server = await startServer();
      await started;
      await pumpEventQueue();
      await show(_roomA);
      await delivered(() => server.click(server.received.single.id));

      expect(server.received.single.replacesId, 0);
      expect(openedRooms, [_roomA]);
    });
  });

  group('without a session bus', () {
    Future<void> expectNothingToHappen(LinuxNotifications notifications) async {
      await notifications.start(
        LinuxNotificationHandlers(onOpened: openedRooms.add),
      );
      await notifications.show(
        roomId: _roomA,
        title: 'Room',
        body: 'hello',
        labels: const LinuxNotificationLabels(
          open: 'Open',
          markRead: 'Mark as read',
          reply: 'Reply',
          replyPlaceholder: 'Write a reply',
        ),
      );
      await notifications.close(_roomA);
      await notifications.closeAll();
      // An uncaught error from the background would fail the test here.
      await pumpEventQueue();
    }

    test('drops notifications when nothing listens on the socket', () async {
      final missing = DBusAddress.unix(path: '${socketDir.path}/missing');

      await expectNothingToHappen(
        LinuxNotifications(connect: () => DBusClient(missing)),
      );
    });

    test('drops notifications with an address the client cannot use', () async {
      await expectNothingToHappen(
        LinuxNotifications(
          connect: () => DBusClient(DBusAddress('unixexec:path=/bin/false')),
        ),
      );
    });

    test('drops notifications with a malformed address', () async {
      await expectNothingToHappen(
        LinuxNotifications(connect: () => DBusClient(DBusAddress('no-colon'))),
      );
    });
  });

  test('drops notifications quietly while the session bus is away', () async {
    final server = await startServer();
    await notifications.start(
      LinuxNotificationHandlers(onOpened: openedRooms.add),
    );
    await show(_roomA);

    await bus.close();
    await clientNoticesClosure();
    await show(_roomA);
    await show(_roomA);

    expect(server.received, hasLength(1));
  });

  test('a call the bus took down with it does not block anything', () async {
    final server = await startServer();
    await notifications.start(
      LinuxNotificationHandlers(onOpened: openedRooms.add),
    );
    server.replyGate = Completer();
    final unanswered = show(_roomA);
    await server.arrivals.first;

    await bus.close();
    await clientNoticesClosure();
    await notifications.close(_roomA);
    await notifications.closeAll();
    await show(_roomB);

    await unanswered;
    await show(_roomA);
    expect(server.received, hasLength(1));
  });
}
