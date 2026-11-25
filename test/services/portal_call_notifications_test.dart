// What this tests runs only on Linux, and the dbus package cannot
// authenticate on other hosts, where every test would wait out its timeout.

@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/portal_call_notifications.dart';

import '../support/fake_notification_portal.dart';
import '../support/memory_notification_record.dart';

const _labels = CallNotificationLabels(
  open: 'Open',
  answer: 'Answer',
  decline: 'Decline',
);

void main() {
  late Directory socketDir;
  late DBusServer bus;
  late DBusAddress address;
  late DBusClient client;
  late PortalCallNotifications notifications;
  late List<String> events;

  setUp(() async {
    socketDir = await Directory.systemTemp.createTemp('meteor-dbus');
    bus = DBusServer();
    address = await bus.listenAddress(DBusAddress.unix(dir: socketDir));
    client = DBusClient(address);
    events = [];
    notifications = PortalCallNotifications(connect: () => client)
      ..callHandlers = CallNotificationHandlers(
        onOpened: (call, token) => events.add('open ${call.callId} $token'),
        onAnswered: (call, token) => events.add(
          'answer ${call.callId} of ${call.accountId} in ${call.roomId} $token',
        ),
        onDeclined: (call) => events.add('decline ${call.callId}'),
      );
  });

  tearDown(() async {
    await bus.close();
    await socketDir.delete(recursive: true);
  });

  Future<FakeNotificationPortal> startPortal({
    int version = 2,
    Map<String, DBusValue> supportedOptions = const {},
  }) => FakeNotificationPortal.start(
    DBusClient(address),
    version: version,
    supportedOptions: supportedOptions,
  );

  Future<void> showCall(String callId, {bool ringsHere = true}) =>
      notifications.showCall(
        call: (accountId: '@me:x', roomId: '!room:x', callId: callId),
        title: 'Bob',
        body: 'Incoming voice call',
        labels: _labels,
        ringsHere: ringsHere,
      );

  /// Returns once the signal [emit] sends has reached [notifications], which
  /// subscribed to it first.
  Future<void> delivered(Future<void> Function() emit) async {
    final invoked = DBusSignalStream(client, name: 'ActionInvoked').first;
    await client.getId();
    await emit();
    await invoked;
    await pumpEventQueue();
  }

  final callOptions = {
    'category': DBusArray.string(['im.received', 'call.incoming']),
    'button-purpose': DBusArray.string([
      'call.accept',
      'call.decline',
      'call.hang-up',
    ]),
  };

  test('uses the call category and button purposes the portal lists', () async {
    final portal = await startPortal(supportedOptions: callOptions);

    await showCall(r'$ring');

    final added = portal.added.single;
    expect(added.id, r'$ring');
    expect(added.fields['title'], const DBusString('Bob'));
    expect(added.fields['body'], const DBusString('Incoming voice call'));
    expect(added.fields['category'], const DBusString('call.incoming'));
    expect(added.fields['priority'], const DBusString('urgent'));
    expect(added.fields['sound'], const DBusString('silent'));
    expect(added.fields['default-action'], const DBusString('call-open'));
    expect(added.buttons, [
      {
        'label': const DBusString('Decline'),
        'action': const DBusString('call-decline'),
        'target': const DBusString(r'$ring'),
        'purpose': const DBusString('call.decline'),
      },
      {
        'label': const DBusString('Answer'),
        'action': const DBusString('call-accept'),
        'target': const DBusString(r'$ring'),
        'purpose': const DBusString('call.accept'),
      },
    ]);
  });

  test(
    'without them in SupportedOptions, sends plain labelled buttons',
    () async {
      final portal = await startPortal(
        supportedOptions: {
          'category': DBusArray.string(['im.received']),
        },
      );

      await showCall(r'$ring', ringsHere: false);

      final added = portal.added.single;
      expect(added.fields, isNot(contains('category')));
      expect(added.fields, isNot(contains('sound')));
      expect(added.fields['priority'], const DBusString('high'));
      expect(added.buttons.map((button) => button['label']), [
        const DBusString('Decline'),
        const DBusString('Answer'),
      ]);
      expect(
        added.buttons.where((button) => button.containsKey('purpose')),
        isEmpty,
      );
    },
  );

  test('sends nothing of version 2 to a portal of version 1', () async {
    final portal = await startPortal(version: 1);

    await showCall(r'$ring');

    final added = portal.added.single;
    expect(
      added.fields.keys,
      unorderedEquals([
        'title',
        'body',
        'priority',
        'default-action',
        'default-action-target',
        'buttons',
      ]),
    );
    expect(
      added.buttons.where((button) => button.containsKey('purpose')),
      isEmpty,
    );
  });

  test('the buttons answer and decline, with the activation token', () async {
    final portal = await startPortal(supportedOptions: callOptions);
    await showCall(r'$one');
    await showCall(r'$two');

    await delivered(
      () => portal.invoke(
        r'$two',
        'call-accept',
        target: const DBusString(r'$two'),
        token: 'token-2',
      ),
    );
    await delivered(
      () => portal.invoke(
        r'$one',
        'call-decline',
        target: const DBusString(r'$one'),
      ),
    );
    await delivered(
      () => portal.invoke(
        r'$one',
        'call-open',
        target: const DBusString(r'$one'),
        token: 'token-1',
      ),
    );

    expect(events, [
      r'answer $two of @me:x in !room:x token-2',
      r'decline $one',
      r'open $one token-1',
    ]);
  });

  test('a portal of version 1 hands no token along', () async {
    final portal = await startPortal(version: 1);
    await showCall(r'$ring');

    await delivered(
      () => portal.invoke(
        r'$ring',
        'call-accept',
        target: const DBusString(r'$ring'),
      ),
    );

    expect(events, [r'answer $ring of @me:x in !room:x null']);
  });

  test('is taken back once the call stops ringing, and ignores its buttons '
      'from then on', () async {
    final portal = await startPortal();
    await showCall(r'$ring');

    await notifications.closeCall(r'$ring');
    expect(portal.removed, [r'$ring']);

    await delivered(() => portal.invoke(r'$ring', 'call-accept'));
    expect(events, isEmpty);
  });

  test('one taken back while the portal is asked what it offers is never '
      'added', () async {
    final portal = await startPortal(supportedOptions: callOptions);
    portal.propertyGate = Completer();

    final asked = portal.propertyReads.first;
    final showing = showCall(r'$ring');
    await asked;
    await notifications.closeCall(r'$ring');
    portal.propertyGate!.complete();
    await showing;

    expect(portal.added, isEmpty);
  });

  test('one taken back while being added is removed', () async {
    final portal = await startPortal();
    portal.replyGate = Completer();

    final adding = portal.additions.first;
    final showing = showCall(r'$ring');
    await adding;
    final removed = portal.removals.first;
    await notifications.closeCall(r'$ring');
    portal.replyGate!.complete();
    await showing;

    expect(await removed, r'$ring');
    expect(portal.added.single.id, r'$ring');
  });

  group('of calls left up by an earlier run', () {
    late MemoryNotificationRecord record;

    setUp(() => record = MemoryNotificationRecord());

    /// A run of the app, as a hot restart starts one: a new connection, the
    /// same record.
    PortalCallNotifications run() => PortalCallNotifications(
      connect: () => DBusClient(address),
      record: record,
    );

    test('are written down only while up', () async {
      await startPortal();
      final earlier = run();
      await earlier.showCall(
        call: (accountId: '@me:x', roomId: '!room:x', callId: r'$ring'),
        title: 'Bob',
        body: 'Incoming voice call',
        labels: _labels,
        ringsHere: true,
      );
      await pumpEventQueue();
      expect(record.entries, [r'$ring']);

      await earlier.closeCall(r'$ring');
      await pumpEventQueue();
      expect(record.entries, isEmpty);
    });

    test('are taken back by the next run once it starts', () async {
      final portal = await startPortal();
      record.entries = [r'$left'];
      final removed = portal.removals.first;
      final emptied = record.writes.firstWhere((entries) => entries.isEmpty);

      await run().start();

      expect(await removed, r'$left');
      await emptied;
    });

    test(
      'one of a call still ringing is shown again, not taken back',
      () async {
        final portal = await startPortal();
        record.entries = [r'$ringing'];
        final added = portal.additions.first;

        await run().showCall(
          call: (accountId: '@me:x', roomId: '!room:x', callId: r'$ringing'),
          title: 'Bob',
          body: 'Incoming voice call',
          labels: _labels,
          ringsHere: true,
        );
        await added;
        await pumpEventQueue();

        expect(portal.removed, isEmpty);
        expect(record.entries, [r'$ringing']);
      },
    );
  });

  test('without a portal, drops notifications without an error', () async {
    await showCall(r'$ring');
    await notifications.closeCall(r'$ring');
  });
}
