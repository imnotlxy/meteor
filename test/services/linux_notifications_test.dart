// What this tests runs only on Linux, and the dbus package cannot
// authenticate on other hosts, where every test would wait out its timeout.

@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/linux_notifications.dart';
import 'package:meteor/services/notification_avatar.dart';

import '../support/fake_notification_server.dart';
import '../support/memory_notification_record.dart';

const _roomA = '!a:localhost';
const _roomB = '!b:localhost';
const _account = '@me:localhost';

void main() {
  late Directory socketDir;
  late DBusServer bus;
  late DBusAddress address;
  late List<String> openedRooms;
  late _TestClient client;
  late LinuxNotifications notifications;

  setUp(() async {
    socketDir = await Directory.systemTemp.createTemp('meteor-dbus');
    bus = DBusServer();
    address = await bus.listenAddress(DBusAddress.unix(dir: socketDir));
    openedRooms = [];
    client = _TestClient(address);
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

    group('of a call', () {
      late List<String> callEvents;
      late List<NotifiedCall> pressedCalls;
      late CallNotificationHandlers handlers;

      setUp(() {
        callEvents = [];
        pressedCalls = [];
        notifications.callHandlers = handlers = CallNotificationHandlers(
          onOpened: (call, token) {
            pressedCalls.add(call);
            callEvents.add('open ${call.callId} $token');
          },
          onAnswered: (call, token) {
            pressedCalls.add(call);
            callEvents.add('answer ${call.callId} $token');
          },
          onDeclined: (call) {
            pressedCalls.add(call);
            callEvents.add('decline ${call.callId}');
          },
        );
      });

      Future<void> showCall(
        String callId, {
        bool ringsHere = true,
        String? accountId = _account,
      }) => notifications.showCall(
        call: (accountId: accountId, roomId: _roomB, callId: callId),
        title: 'Bob',
        body: 'Incoming voice call',
        labels: const CallNotificationLabels(
          open: 'Open',
          answer: 'Answer',
          decline: 'Decline',
        ),
        ringsHere: ringsHere,
      );

      /// Presses [action] of notification [id], which the server then
      /// closes, as real servers do.
      Future<void> press(int id, String action, {String? token}) =>
          delivered(() async {
            if (token != null) await server.activationToken(id, token);
            await server.invoke(id, action);
            await server.expire(id);
          });

      test(
        'has labelled buttons to answer and decline, and stays up',
        () async {
          await showCall(r'$ring');

          final sent = server.received.single;
          expect(sent.summary, 'Bob');
          expect(sent.body, 'Incoming voice call');
          expect(sent.actions, [
            'default',
            'Open',
            'call-decline',
            'Decline',
            'call-accept',
            'Answer',
          ]);
          expect(sent.expireTimeout, 0);
          expect(sent.hints, {
            'desktop-entry': const DBusString('cc.lxy.meteor'),
            'category': const DBusString('call.incoming'),
            'urgency': const DBusByte(2),
            'suppress-sound': const DBusBoolean(true),
          });
        },
      );

      test(
        'leaves the sound to the server when the app does not ring',
        () async {
          await showCall(r'$ring', ringsHere: false);

          expect(
            server.received.single.hints,
            isNot(contains('suppress-sound')),
          );
        },
      );

      test(
        'the buttons answer and decline, with the activation token',
        () async {
          await showCall(r'$one');
          await showCall(r'$two');
          final [one, two] = server.received;

          await press(two.id, 'call-accept', token: 'token-2');
          await press(one.id, 'call-decline', token: 'token-1');

          expect(callEvents, [r'answer $two token-2', r'decline $one']);
          expect(openedRooms, isEmpty);
        },
      );

      test('a click on the notification opens the app', () async {
        await showCall(r'$ring');

        await press(server.received.single.id, 'default');

        expect(callEvents, [r'open $ring null']);
        expect(openedRooms, isEmpty);
      });

      test('a room and a call of the same ID are told apart', () async {
        await show(_roomA);
        await showCall(_roomA);
        final [room, call] = server.received;
        expect(call.replacesId, 0);

        await press(call.id, 'default');
        await delivered(() => server.click(room.id));

        expect(callEvents, ['open $_roomA null']);
        expect(openedRooms, [_roomA]);
      });

      test('is taken back once the call stops ringing', () async {
        await showCall(r'$ring');
        final call = server.received.single;

        final closed = server.closes.first;
        await notifications.closeCall(r'$ring');
        expect(await closed, call.id);
        expect(server.closedIds, [call.id]);

        await delivered(() async {
          await server.invoke(call.id, 'call-accept');
          await server.expire(call.id);
        });
        expect(callEvents, isEmpty);
      });

      test('a press the server sent before it heard of the take-back still '
          'counts, with the account and room of the call', () async {
        server.tellsCloses = false;
        await showCall(r'$ring', accountId: '@other:x');
        final call = server.received.single;
        await notifications.closeCall(r'$ring');

        // The server closes what was pressed, which also tells it closed.
        await press(call.id, 'call-accept');
        expect(callEvents, [r'answer $ring null']);
        expect(pressedCalls, [
          (accountId: '@other:x', roomId: _roomB, callId: r'$ring'),
        ]);

        await press(call.id, 'call-accept');
        expect(callEvents, [r'answer $ring null']);
      });

      test('a press while nobody handles them waits for the next handlers, '
          'as those of the account switched to', () async {
        await showCall(r'$ring');
        final call = server.received.single;
        notifications.callHandlers = null;

        await press(call.id, 'call-decline');
        expect(callEvents, isEmpty);

        notifications.callHandlers = handlers;
        expect(callEvents, [r'decline $ring']);
      });

      /// Presses [action] of notification [id] and returns once the press
      /// has reached [notifications], which subscribed to it first.
      Future<void> pressReached(int id, String action) async {
        final pressed = DBusSignalStream(client, name: 'ActionInvoked').first;
        await client.getId();
        await server.invoke(id, action);
        await pressed;
        await pumpEventQueue();
      }

      test('a press that comes in before the answer naming its notification '
          'counts once the answer is in', () async {
        server.replyGate = Completer();
        final showing = showCall(r'$ring');
        final shown = await server.arrivals.first;

        await pressReached(shown.id, 'call-decline');
        server.replyGate!.complete();
        await showing;
        await pumpEventQueue();

        expect(callEvents, [r'decline $ring']);
      });

      test('a press on a notification of none of the answers that were due '
          'does not count for one shown later', () async {
        await pressReached(1, 'call-decline');
        server.replyGate = Completer();
        final showing = showCall(r'$one');
        await server.arrivals.first;
        await pressReached(2, 'call-decline');
        server.replyGate!.complete();
        await showing;
        server.replyGate = null;

        await showCall(r'$two');
        expect(server.received.map((notification) => notification.id), [1, 2]);
        await pumpEventQueue();

        expect(callEvents, isEmpty);
      });

      test('presses on notifications not of this app, while an answer is '
          'due, are let go once it is in', () async {
        server.replyGate = Completer();
        final showing = showCall(r'$ring');
        await server.arrivals.first;
        for (var id = 100; id < 150; id++) {
          await pressReached(id, 'call-decline');
        }
        expect(notifications.earlyActionCount, 50);

        server.replyGate!.complete();
        await showing;

        expect(notifications.earlyActionCount, 0);
        expect(callEvents, isEmpty);
      });

      test('nothing waits for an answer while the server is asked what it '
          'can do', () async {
        server.capabilitiesGate = Completer();
        final showing = showCall(r'$ring');
        await server.capabilityQuestions.first;

        await pressReached(1, 'call-decline');
        expect(notifications.earlyActionCount, 0);

        server.capabilitiesGate!.complete();
        await showing;
        await pumpEventQueue();
        expect(server.received.single.id, 1);
        expect(callEvents, isEmpty);
      });

      test('the account changing ends the wait for an answer that may never '
          'come', () async {
        server.replyGate = Completer();
        final showing = showCall(r'$ring');
        await server.arrivals.first;
        await pressReached(100, 'call-decline');

        await notifications.closeAll();
        expect(notifications.earlyActionCount, 0);
        await pressReached(101, 'call-decline');
        expect(notifications.earlyActionCount, 0);

        final closed = server.closes.first;
        server.replyGate!.complete();
        await showing;
        expect(await closed, server.received.single.id);
        expect(server.closedIds, [server.received.single.id]);
      });

      test('the last answer due failing lets go of the presses kept for '
          'it', () async {
        await showCall(r'$first');
        server.replyGate = Completer();
        client.garblesNameOwner = true;
        final showing = showCall(r'$ring');
        await server.arrivals.first;
        await pressReached(100, 'call-decline');
        expect(notifications.earlyActionCount, 1);

        server.replyGate!.complete();
        await expectLater(showing, throwsA(isA<DBusReplySignatureException>()));

        expect(notifications.earlyActionCount, 0);
      });

      test(
        'answers coming in the other order each take their own press',
        () async {
          final firstGate = server.replyGate = Completer();
          final showingOne = showCall(r'$one');
          final one = await server.arrivals.first;
          final secondGate = server.replyGate = Completer();
          final showingTwo = showCall(r'$two');
          final two = await server.arrivals.first;
          await pressReached(one.id, 'call-decline');
          await pressReached(two.id, 'call-accept');

          secondGate.complete();
          await showingTwo;
          await pumpEventQueue();
          expect(callEvents, [r'answer $two null']);
          expect(notifications.earlyActionCount, 1);

          firstGate.complete();
          await showingOne;
          await pumpEventQueue();
          expect(callEvents, [r'answer $two null', r'decline $one']);
        },
      );

      test('a click, its token and the close all before the answer act '
          'once, with the token', () async {
        server.replyGate = Completer();
        final showing = showCall(r'$ring');
        final shown = await server.arrivals.first;
        await press(shown.id, 'call-accept', token: 'token-1');
        expect(notifications.earlyActionCount, 1);

        server.replyGate!.complete();
        await showing;
        await pumpEventQueue();

        expect(callEvents, [r'answer $ring token-1']);
        // The close came first as well, so nothing is left to take back.
        await notifications.closeCall(r'$ring');
        expect(server.closedIds, isEmpty);
      });

      test('a press after the close, both before the answer, does not '
          'count', () async {
        server.replyGate = Completer();
        final showing = showCall(r'$ring');
        final shown = await server.arrivals.first;
        await delivered(() => server.expire(shown.id));
        await pressReached(shown.id, 'call-decline');

        server.replyGate!.complete();
        await showing;

        expect(callEvents, isEmpty);
      });

      test('a close of a notification of none of the answers that were due '
          'does not close one shown later', () async {
        server.replyGate = Completer();
        final showing = showCall(r'$one');
        await server.arrivals.first;
        await delivered(() => server.expire(2));
        server.replyGate!.complete();
        await showing;
        server.replyGate = null;

        await showCall(r'$two');
        expect(server.received.map((notification) => notification.id), [1, 2]);
        await notifications.closeCall(r'$two');

        expect(server.closedIds, [2]);
      });

      test('a press and the close that come while the app asks which server '
          'answered act once the answer is in', () async {
        final held = client.holdNameOwner();
        final showing = showCall(r'$ring');
        await held.asked;

        await press(server.received.single.id, 'call-decline');
        held.release();
        await showing;

        expect(callEvents, [r'decline $ring']);
        await notifications.closeCall(r'$ring');
        expect(server.closedIds, isEmpty);
      });

      test('a press kept for one taken back before the answer still reaches '
          'the handlers', () async {
        server.replyGate = Completer();
        final showing = showCall(r'$ring');
        final shown = await server.arrivals.first;
        await pressReached(shown.id, 'call-decline');
        await notifications.closeCall(r'$ring');

        final closed = server.closes.first;
        server.replyGate!.complete();
        await showing;

        expect(callEvents, [r'decline $ring']);
        expect(await closed, shown.id);
        expect(server.closedIds, [shown.id]);
      });

      test('a press kept for a server that went does not reach a notification '
          'of the next one under the same ID', () async {
        server.replyGate = Completer();
        unawaited(showCall(r'$old'));
        final old = await server.arrivals.first;
        await pressReached(old.id, 'call-decline');

        server = await restart(server);
        await showCall(r'$new');
        expect(server.received.single.id, old.id);
        await pumpEventQueue();

        expect(callEvents, isEmpty);
      });

      test('one taken back on its way does not stay up', () async {
        server.replyGate = Completer();
        final showing = showCall(r'$ring');
        await server.arrivals.first;

        await notifications.closeCall(r'$ring');
        final closed = server.closes.first;
        server.replyGate!.complete();
        await showing;

        expect(await closed, server.received.single.id);
      });

      test(
        'a press on one taken back on its way, which the server has not '
        'closed yet, reaches the handlers, as it names its account',
        () async {
          server
            ..tellsCloses = false
            ..replyGate = Completer();
          final showing = showCall(r'$ring');
          await server.arrivals.first;

          await notifications.closeCall(r'$ring');
          final closed = server.closes.first;
          server.replyGate!.complete();
          await showing;
          await closed;

          await pressReached(server.received.single.id, 'call-decline');
          expect(callEvents, [r'decline $ring']);
          expect(pressedCalls.single.accountId, _account);
        },
      );
    });
  });

  group('of calls left up by an earlier run', () {
    late FakeNotificationServer server;
    late MemoryNotificationRecord record;

    setUp(() async {
      server = await startServer();
      record = MemoryNotificationRecord();
    });

    /// A run of the app, as a hot restart starts one: a new connection, the
    /// same record.
    Future<LinuxNotifications> run() async {
      final run = LinuxNotifications(
        connect: () => DBusClient(address),
        callRecord: record,
      );
      await run.start(const LinuxNotificationHandlers());
      return run;
    }

    Future<int> leaveCallUp(LinuxNotifications run, String callId) async {
      final written = record.writes.firstWhere((list) => list.isNotEmpty);
      await run.showCall(
        call: (accountId: _account, roomId: _roomB, callId: callId),
        title: 'Bob',
        body: 'Incoming voice call',
        labels: const CallNotificationLabels(
          open: 'Open',
          answer: 'Answer',
          decline: 'Decline',
        ),
        ringsHere: true,
      );
      await written;
      return server.received.last.id;
    }

    test('are taken back by the next run', () async {
      final left = await leaveCallUp(await run(), r'$ring');
      expect(server.closedIds, isEmpty);

      final emptied = record.writes.firstWhere((list) => list.isEmpty);
      final closed = server.closes.first;
      await run();

      expect(await closed, left);
      await emptied;
    });

    test('are written down only while up, and only for calls', () async {
      final earlier = await run();
      await earlier.show(
        roomId: _roomA,
        title: 'Bob',
        body: 'hi',
        labels: const LinuxNotificationLabels(
          open: 'Open',
          markRead: 'Mark as read',
          reply: 'Reply',
          replyPlaceholder: 'Write a reply',
        ),
      );
      await leaveCallUp(earlier, r'$ring');
      expect(record.entries, hasLength(1));

      await earlier.closeCall(r'$ring');
      expect(record.entries, isEmpty);

      final closedCall = server.received.last.id;
      final saved = record.writes.first;
      final next = await run();
      await saved;
      // Sent after any taking back, on the same connection.
      await leaveCallUp(next, r'$next');
      expect(server.closedIds, [closedCall]);
    });

    test('are left alone once the server they were on has gone', () async {
      await leaveCallUp(await run(), r'$ring');
      await server.stop();
      server = await startServer();

      final emptied = record.writes.firstWhere((list) => list.isEmpty);
      final next = await run();
      await emptied;
      // Sent after any taking back, on the same connection.
      await leaveCallUp(next, r'$next');
      expect(server.closedIds, isEmpty);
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

/// A client whose bus may answer what it cannot read.
class _TestClient extends DBusClient {
  _TestClient(super.address);

  /// Makes asking who owns a name fail as an unreadable answer does.
  bool garblesNameOwner = false;

  _HeldNameOwner? _held;

  /// Holds back the answer to the next question of who owns a name, so that
  /// what the server sends meanwhile arrives first.
  _HeldNameOwner holdNameOwner() => _held = _HeldNameOwner();

  @override
  Future<String?> getNameOwner(String name) async {
    if (_held case final held?) {
      _held = null;
      held._asked.complete();
      await held._released.future;
    }
    if (garblesNameOwner) {
      throw DBusReplySignatureException(
        'GetNameOwner',
        DBusMethodSuccessResponse([const DBusUint32(0)]),
      );
    }
    return super.getNameOwner(name);
  }
}

class _HeldNameOwner {
  final _asked = Completer<void>();
  final _released = Completer<void>();

  Future<void> get asked => _asked.future;

  void release() => _released.complete();
}
