import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_alerts.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_notifications.dart';

import '../../pages/call/call_fakes.dart';

void main() {
  test('the ring is shipped in a form for each platform\'s player', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final asset in [AssetRingtone.oggAsset, AssetRingtone.aacAsset]) {
      expect(File(asset).existsSync(), isTrue, reason: asset);
      expect(pubspec, contains('- $asset'), reason: asset);
    }
  });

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
      elsewhere: CallNotificationHandlers(
        onOpened: (call, token) => actions.add('open elsewhere $call $token'),
        onAnswered: (call, token) =>
            actions.add('answer elsewhere $call $token'),
        onDeclined: (call) => actions.add('decline elsewhere $call'),
      ),
    );
  });

  tearDown(() => alerts.dispose());

  CallNotificationHandlers handlers() => outlets.notifications.callHandlers!;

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

  group('where the desktop rings for calls', () {
    late AlertHarness desktop;
    late CallAlerts ringingOnDesktop;

    setUp(() {
      alerts.dispose();
      desktop = AlertHarness(ringsForCalls: true);
      ringingOnDesktop = CallAlerts(
        center: calls.center,
        outlets: desktop.outlets,
        localizations: () => lookupAppLocalizations(const Locale('en')),
        mayNotify: () => mayNotify,
        onAnswer: (call) => actions.add('answer ${call.eventId}'),
        onDecline: (call) => actions.add('decline ${call.eventId}'),
        elsewhere: CallNotificationHandlers(
          onOpened: (call, token) {},
          onAnswered: (call, token) {},
          onDeclined: (call) {},
        ),
      );
    });

    tearDown(() => ringingOnDesktop.dispose());

    test('the app rings only until the notification is up', () async {
      calls.directory.ring([incoming()]);
      await settle();

      expect(desktop.log, [
        'ask attention',
        'ring',
        r'notify $ring',
        'stop ringing',
      ]);
      expect(desktop.ringtone.playing, isFalse);
    });

    test(
      'the app keeps ringing while the settings allow no notification',
      () async {
        mayNotify = false;
        calls.directory.ring([incoming()]);
        await settle();
        expect(desktop.ringtone.playing, isTrue);

        mayNotify = true;
        ringingOnDesktop.reconsider();
        await settle();
        expect(desktop.ringtone.playing, isFalse);
      },
    );

    test(
      'the app keeps ringing when the desktop refuses the notification',
      () async {
        desktop.notifications.refuses = true;
        calls.directory.ring([incoming()]);
        await settle();

        expect(desktop.ringtone.playing, isTrue);
      },
    );

    test('a notification that comes up for a round of ringing that is over '
        'does not silence the next round of the same call', () async {
      final firstShow = Completer<void>();
      desktop.notifications.showGate = firstShow;
      calls.directory.ring([incoming()]);
      await settle();
      calls.directory.ring([]);
      await settle();
      final lookUp = Completer<void>();
      calls.directory.memberGate = lookUp;
      calls.directory.ring([incoming()]);
      await settle();

      firstShow.complete();
      await settle();
      expect(desktop.ringtone.playing, isTrue);

      lookUp.complete();
      await settle();
      expect(desktop.ringtone.playing, isFalse);
    });

    test('a call that rings anew after its notification went rings in the '
        'app until a notification is up again', () async {
      calls.directory.ring([incoming()]);
      await settle();
      calls.directory.ring([]);
      await settle();
      mayNotify = false;
      calls.directory.ring([incoming()]);
      await settle();

      expect(desktop.ringtone.playing, isTrue);
    });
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

    handlers().onAnswered(notified(r'$ring'), 'token');
    handlers().onDeclined(notified(r'$other', roomId: '!other:x'));
    handlers().onOpened(notified(r'$other', roomId: '!other:x'), 'another');

    expect(actions, [r'answer $ring', r'decline $other']);
    expect(outlets.log, ['present token', 'present another']);
  });

  test('a notification names the call\'s account and room', () async {
    calls.directory.ring([incoming(roomId: '!other:x', eventId: r'$other')]);
    await settle();

    expect(outlets.notifications.named, {
      r'$other': (accountId: me, roomId: '!other:x', callId: r'$other'),
    });
  });

  test('the buttons of another account\'s call go elsewhere, even when the '
      'same call rings here as well', () async {
    calls.directory.ring([incoming()]);
    await settle();
    outlets.log.clear();
    final theirs = notified(r'$ring', accountId: '@them:x');

    handlers().onAnswered(theirs, 'token');
    handlers().onOpened(theirs, 'another');
    handlers().onDeclined(theirs);
    await settle();

    expect(actions, [
      'answer elsewhere $theirs token',
      'open elsewhere $theirs another',
      'decline elsewhere $theirs',
    ]);
    expect(outlets.log, isEmpty);
  });

  test('a call whose notification names no account is this one\'s', () async {
    calls.directory.ring([incoming()]);
    await settle();

    handlers().onAnswered(notified(r'$ring', accountId: null), null);

    expect(actions, [r'answer $ring']);
  });

  test('a call answered before a switch to this account is answered once '
      'the account tells it rings', () async {
    final switched = CallHarness();
    final switchedAlerts = CallAlerts(
      center: switched.center,
      outlets: AlertHarness().outlets,
      localizations: () => lookupAppLocalizations(const Locale('en')),
      mayNotify: () => true,
      onAnswer: (call) => actions.add('answer ${call.eventId}'),
      onDecline: (call) => actions.add('decline ${call.eventId}'),
      elsewhere: CallNotificationHandlers(
        onOpened: (_, _) {},
        onAnswered: (_, _) {},
        onDeclined: (_) {},
      ),
    );
    addTearDown(switchedAlerts.dispose);

    switchedAlerts.answerOnceRinging(r'$ring');
    await settle();
    expect(actions, isEmpty);

    switched.directory.incoming = [incoming()];
    await switched.center.start();
    await settle();
    expect(actions, [r'answer $ring']);
  });

  test('a call answered before a switch to this account that has stopped '
      'ringing here is not answered should it ring again', () async {
    alerts.answerOnceRinging(r'$ring');
    await settle();

    calls.directory.ring([incoming()]);
    await settle();
    expect(actions, isEmpty);
  });

  test('buttons of a call no longer ringing do nothing', () async {
    calls.directory.ring([incoming()]);
    await settle();
    calls.directory.ring([]);
    await settle();
    outlets.log.clear();

    handlers().onAnswered(notified(r'$ring'), null);
    handlers().onDeclined(notified(r'$ring'));
    handlers().onOpened(notified(r'$ring'), null);

    expect(actions, isEmpty);
    expect(outlets.log, isEmpty);
  });

  test(
    'a button pressed before its call rings here acts once it does, as '
    'one of a notification an earlier run left that starts the app',
    () async {
      handlers().onAnswered(notified(r'$ring'), null);
      handlers().onDeclined(notified(r'$other', roomId: '!other:x'));
      await settle();
      expect(actions, isEmpty);

      calls.directory.ring([incoming()]);
      await settle();
      expect(actions, [r'answer $ring']);
      expect(outlets.log, contains('present null'));

      calls.directory.ring([incoming(roomId: '!other:x', eventId: r'$other')]);
      await settle();
      expect(actions, [r'answer $ring', r'decline $other']);

      calls.directory.ring([incoming(eventId: r'$ring')]);
      await settle();
      expect(actions, [r'answer $ring', r'decline $other']);
    },
  );

  test('a button of a call that stopped ringing does not wait for it to '
      'ring again', () async {
    calls.directory.ring([incoming()]);
    await settle();
    calls.directory.ring([]);
    await settle();

    handlers().onAnswered(notified(r'$ring'), null);
    calls.directory.ring([incoming()]);
    await settle();

    expect(actions, isEmpty);
  });

  test('a call that stops ringing is withdrawn even when it was never '
      'notified of, for the push the system may show of it', () async {
    mayNotify = false;
    calls.directory.ring([incoming()]);
    await settle();
    calls.directory.ring([]);
    await settle();

    expect(outlets.log, contains(r'withdraw $ring'));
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
    // The push the system may have shown of it goes all the same.
    expect(outlets.log, contains(r'withdraw $ring'));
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
