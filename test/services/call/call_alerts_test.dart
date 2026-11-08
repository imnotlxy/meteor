import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_alerts.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/linux_notifications.dart';

import '../../pages/call/call_fakes.dart';

void main() {
  late CallHarness calls;
  late AlertHarness outlets;
  late List<String> actions;
  late bool mayNotify;
  late CallAlerts alerts;

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  setUp(() async {
    calls = CallHarness();
    outlets = AlertHarness();
    actions = [];
    mayNotify = true;
    await calls.center.start();
    alerts = CallAlerts(
      center: calls.center,
      outlets: outlets.outlets,
      localizations: () => lookupAppLocalizations(const Locale('en')),
      mayNotify: () => mayNotify,
      onAnswer: (call) => actions.add('answer ${call.eventId}'),
      onDecline: (call) => actions.add('decline ${call.eventId}'),
    );
  });

  tearDown(() => alerts.dispose());

  LinuxCallNotificationHandlers handlers() =>
      outlets.notifications.callHandlers!;

  test('a call ringing rings, asks for attention and is notified of', () async {
    calls.directory.ring([incoming()]);
    await settle();

    expect(outlets.log, ['ask attention', 'ring', r'notify $ring']);
    expect(outlets.notifications.shown, {
      r'$ring': (title: 'Bob', body: 'Incoming voice call', ringsHere: true),
    });
    final labels = outlets.notifications.lastLabels!;
    expect(
      (labels.open, labels.answer, labels.decline),
      ('Open', 'Answer', 'Decline'),
    );
  });

  test('everything stops once the call stops ringing', () async {
    calls.directory.ring([incoming()]);
    await settle();
    outlets.log.clear();

    calls.directory.ring([]);
    await settle();

    expect(
      outlets.log,
      unorderedEquals([r'withdraw $ring', 'clear attention', 'stop ringing']),
    );
    expect(outlets.notifications.shown, isEmpty);
  });

  test('answering here stops it as well', () async {
    calls.directory.ring([incoming()]);
    await settle();
    outlets.log.clear();

    await calls.center.answer(calls.center.ringing.single);

    expect(
      outlets.log,
      unorderedEquals([r'withdraw $ring', 'clear attention', 'stop ringing']),
    );
  });

  test('a call in a group room is notified of, but does not ring', () async {
    calls.directory.rooms['!group:x'] = const CallRoomInfo(
      name: 'Team',
      isDirect: false,
    );
    calls.directory.ring([
      incoming(
        roomId: '!group:x',
        eventId: r'$group',
        kind: IncomingCallKind.notification,
        intent: CallIntent.video,
      ),
    ]);
    await settle();

    expect(outlets.log, ['ask attention', r'notify $group']);
    expect(outlets.notifications.shown[r'$group'], (
      title: 'Bob',
      body: 'Incoming voice call · Call in Team',
      ringsHere: false,
    ));
    expect(outlets.ringtone.playing, isFalse);
  });

  test('rings while any call that rings is ringing', () async {
    final group = incoming(
      roomId: '!group:x',
      eventId: r'$group',
      kind: IncomingCallKind.notification,
    );
    calls.directory.ring([group]);
    await settle();
    expect(outlets.ringtone.playing, isFalse);

    calls.directory.ring([group, incoming()]);
    await settle();
    expect(outlets.ringtone.playing, isTrue);

    calls.directory.ring([group]);
    await settle();
    expect(outlets.ringtone.playing, isFalse);
    expect(outlets.log, isNot(contains('clear attention')));
    expect(outlets.notifications.shown.keys, [r'$group']);
  });

  test('a caller without a profile is named by the user ID', () async {
    calls.directory.members.clear();
    calls.directory.ring([incoming()]);
    await settle();

    expect(outlets.notifications.shown[r'$ring']?.title, bob);
  });

  test('the buttons of the notification answer and decline the call', () async {
    calls.directory.ring([
      incoming(),
      incoming(roomId: '!other:x', eventId: r'$other'),
    ]);
    await settle();
    outlets.log.clear();

    handlers().onAnswered(r'$ring', 'token');
    handlers().onDeclined(r'$other');
    handlers().onOpened(r'$other', 'another');

    expect(actions, [r'answer $ring', r'decline $other']);
    expect(outlets.log, ['present token', 'present another']);
  });

  test('buttons of a call no longer ringing do nothing', () async {
    calls.directory.ring([incoming()]);
    await settle();
    calls.directory.ring([]);
    await settle();
    outlets.log.clear();

    handlers().onAnswered(r'$ring', null);
    handlers().onDeclined(r'$ring');
    handlers().onOpened(r'$ring', null);

    expect(actions, isEmpty);
    expect(outlets.log, isEmpty);
  });

  test('without leave from the settings, only the notification waits until '
      'they allow it', () async {
    mayNotify = false;
    calls.directory.ring([incoming()]);
    await settle();
    expect(outlets.log, ['ask attention', 'ring']);

    alerts.reconsider();
    await settle();
    expect(outlets.log, ['ask attention', 'ring']);

    mayNotify = true;
    alerts.reconsider();
    await settle();
    alerts.reconsider();
    await settle();
    expect(outlets.log, ['ask attention', 'ring', r'notify $ring']);
  });

  test('a call that stops ringing while its caller is looked up is not '
      'notified of', () async {
    final lookUp = Completer<void>();
    calls.directory.memberGate = lookUp;
    calls.directory.ring([incoming()]);
    await settle();
    calls.directory.ring([]);
    await settle();
    lookUp.complete();
    await settle();

    expect(outlets.log, isNot(contains(r'notify $ring')));
    expect(outlets.notifications.shown, isEmpty);
  });

  test('a call is not notified of once the settings stop allowing it while '
      'its caller is looked up, and is once they allow it again', () async {
    final lookUp = Completer<void>();
    calls.directory.memberGate = lookUp;
    calls.directory.ring([incoming()]);
    await settle();
    mayNotify = false;
    alerts.reconsider();
    lookUp.complete();
    await settle();
    expect(outlets.log, ['ask attention', 'ring']);

    calls.directory.memberGate = null;
    mayNotify = true;
    alerts.reconsider();
    await settle();
    expect(outlets.log, ['ask attention', 'ring', r'notify $ring']);
  });

  test('ends everything when the account goes', () async {
    calls.directory.ring([incoming()]);
    await settle();
    outlets.log.clear();

    alerts.dispose();
    calls.directory.ring([incoming(eventId: r'$next')]);
    await settle();

    expect(
      outlets.log,
      unorderedEquals([r'withdraw $ring', 'clear attention', 'stop ringing']),
    );
    expect(outlets.notifications.callHandlers, isNull);
  });
}
