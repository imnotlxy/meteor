import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/call/call_alerts.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/windows_call_notifications.dart';

import '../pages/call/call_fakes.dart';

/// Toasts as Windows keeps them, by ID.
class FakeToasts implements WindowsToasts {
  final shown = <int, String>{};
  final log = <String>[];

  @override
  Future<void> show(int id, String xml) async {
    log.add('show $id');
    shown[id] = xml;
  }

  @override
  Future<void> cancel(int id) async {
    log.add('cancel $id');
    shown.remove(id);
    left.removeWhere((toast) => toast.id == id);
  }

  /// What an earlier run left in the Action Center.
  final left = <DeliveredToast>[];

  @override
  Future<List<DeliveredToast>> delivered() async => [
    ...left,
    for (final MapEntry(key: id, value: xml) in shown.entries)
      (id: id, launch: _payloadIn(xml)),
  ];
}

const _labels = CallNotificationLabels(
  open: 'Open',
  answer: 'Answer',
  decline: 'Decline',
);

/// The `arguments` of the button labelled [label], or the toast's `launch`.
String _payloadIn(String xml, {String? label}) {
  final pattern = label == null
      ? RegExp(r'<toast [^>]*launch="([^"]*)"')
      : RegExp('<action content="$label" arguments="([^"]*)"');
  final escaped = pattern.firstMatch(xml)![1]!;
  return escaped.replaceAll('&quot;', '"').replaceAll('&amp;', '&');
}

void main() {
  late FakeToasts toasts;
  late WindowsCallNotifications notifications;
  late List<String> pressed;
  late String? front;

  final handlers = CallNotificationHandlers(
    onOpened: (callId, token) => pressed.add('open $callId $token'),
    onAnswered: (callId, token) => pressed.add('answer $callId $token'),
    onDeclined: (callId) => pressed.add('decline $callId'),
  );

  setUp(() {
    toasts = FakeToasts();
    front = '@a:x';
    notifications = WindowsCallNotifications(
      toasts: toasts,
      accountInFront: () => front,
    );
    pressed = [];
    // As the `CallAlerts` of the account in front sets them.
    notifications.callHandlers = handlers;
  });

  Future<void> showRing({String callId = r'$ring', bool ringsHere = true}) =>
      notifications.showCall(
        callId: callId,
        title: 'Bob & <Alice>',
        body: 'Incoming voice call',
        labels: _labels,
        ringsHere: ringsHere,
      );

  int idOf(String callId, {String account = '@a:x'}) =>
      WindowsCallNotifications.toastIdOf(account, callId);

  String payloadOf(String action, String callId, {String account = '@a:x'}) =>
      _payloadIn(
        WindowsCallNotifications.callToastXml(
          accountId: account,
          callId: callId,
          title: 'Bob',
          body: 'Incoming voice call',
          labels: _labels,
          ringsHere: true,
        ),
        label: switch (action) {
          'answer' => 'Answer',
          'decline' => 'Decline',
          _ => null,
        },
      );

  test('a call shows a silent incoming call toast with answer and decline '
      'buttons', () async {
    await showRing();

    final xml = toasts.shown[idOf(r'$ring')]!;
    expect(xml, startsWith('<toast scenario="incomingCall"'));
    expect(xml, contains('useButtonStyle="true"'));
    expect(xml, contains('>Bob &amp; &lt;Alice&gt;</text>'));
    expect(xml, contains('>Incoming voice call</text>'));
    expect(
      xml,
      matches(
        RegExp(
          '<action content="Answer" [^>]*activationType="foreground" '
          'hint-buttonStyle="Success"/>',
        ),
      ),
    );
    expect(
      xml,
      matches(
        RegExp(
          '<action content="Decline" [^>]*activationType="background" '
          'hint-buttonStyle="Critical"/>',
        ),
      ),
    );
    expect(xml, contains('<audio silent="true"/>'));
  });

  test('a call the app does not ring for sounds once', () async {
    await showRing(ringsHere: false);

    final xml = toasts.shown[idOf(r'$ring')]!;
    expect(xml, isNot(contains('silent')));
    expect(xml, contains('loop="false"'));
  });

  test('the same call has the same toast ID in every run, and calls and '
      'accounts differ', () {
    expect(
      idOf(r'$ring'),
      WindowsCallNotifications.toastIdOf('@a:x', r'$ring'),
    );
    expect(idOf(r'$ring'), isNot(idOf(r'$other')));
    expect(idOf(r'$ring'), isNot(idOf(r'$ring', account: '@b:x')));
    expect(idOf(r'$ring'), inInclusiveRange(0, 0x7fffffff));
  });

  test('closing takes the toast back by its tag, also one an earlier run '
      'showed', () async {
    await showRing();
    toasts.left.add((id: idOf(r'$left'), launch: null));
    await notifications.closeCall(r'$ring');
    await notifications.closeCall(r'$left');

    expect(toasts.shown, isEmpty);
    expect(toasts.left, isEmpty);
    expect(toasts.log, [
      'show ${idOf(r'$ring')}',
      'cancel ${idOf(r'$ring')}',
      'cancel ${idOf(r'$left')}',
    ]);
  });

  test('the buttons and the toast itself reach the handlers', () async {
    await showRing();
    final xml = toasts.shown[idOf(r'$ring')]!;

    for (final payload in [
      _payloadIn(xml, label: 'Answer'),
      _payloadIn(xml, label: 'Decline'),
      _payloadIn(xml),
    ]) {
      expect(notifications.handleActivation(payload), isTrue);
    }

    expect(pressed, [
      r'answer $ring null',
      r'decline $ring',
      r'open $ring null',
    ]);
  });

  test("a message toast's click is not a call's", () {
    expect(notifications.handleActivation('!room:x'), isFalse);
    expect(
      notifications.handleActivation(
        const NotificationTarget(roomId: '!room:x', accountId: '@a:x').encode(),
      ),
      isFalse,
    );
    expect(notifications.handleActivation(null), isFalse);
    expect(notifications.handleActivation('{not json'), isFalse);
    expect(pressed, isEmpty);
  });

  test('a press before anyone handles calls waits for the handlers, as when '
      'the toast started the app', () {
    notifications.callHandlers = null;
    expect(
      notifications.handleActivation(payloadOf('answer', r'$ring')),
      isTrue,
    );
    expect(pressed, isEmpty);

    notifications.callHandlers = handlers;
    expect(pressed, [r'answer $ring null']);

    notifications.callHandlers = null;
    notifications.callHandlers = handlers;
    expect(pressed, [r'answer $ring null'], reason: 'handed over once');
  });

  test('starting takes back the toasts of calls an earlier run left, but '
      'not those of calls ringing again or of rooms', () async {
    toasts.left.addAll([
      (id: idOf(r'$left'), launch: payloadOf('open', r'$left')),
      (
        id: idOf(r'$ring', account: '@b:x'),
        launch: payloadOf('open', r'$ring', account: '@b:x'),
      ),
      (id: 7, launch: const NotificationTarget(roomId: '!room:x').encode()),
      (id: 8, launch: null),
    ]);
    await showRing();

    await notifications.start();

    expect(toasts.log, [
      'show ${idOf(r'$ring')}',
      'cancel ${idOf(r'$left')}',
      'cancel ${idOf(r'$ring', account: '@b:x')}',
    ]);
    expect(toasts.shown.keys, [idOf(r'$ring')]);
  });

  test('a button of a toast that started the app answers its call once it '
      'rings, and the call ending takes the toast back', () async {
    notifications.callHandlers = null;
    expect(
      notifications.handleActivation(payloadOf('answer', r'$ring')),
      isTrue,
    );
    toasts.left.add((id: idOf(r'$ring'), launch: payloadOf('open', r'$ring')));

    final calls = CallHarness();
    await calls.center.start();
    final harness = AlertHarness();
    final answered = <String>[];
    final alerts = CallAlerts(
      center: calls.center,
      outlets: CallAlertOutlets(
        notifications: notifications,
        ringtone: harness.ringtone,
        attention: harness.attention,
      ),
      localizations: () => lookupAppLocalizations(const Locale('en')),
      mayNotify: () => false,
      onAnswer: (call) => answered.add(call.eventId),
      onDecline: (call) => answered.add('declined ${call.eventId}'),
    );
    addTearDown(alerts.dispose);
    await pumpEventQueue();
    expect(answered, isEmpty, reason: 'not ringing here yet');

    calls.directory.ring([incoming()]);
    await pumpEventQueue();
    expect(answered, [r'$ring']);

    calls.directory.ring([]);
    await pumpEventQueue();
    expect(toasts.left, isEmpty);
    expect(toasts.log, ['cancel ${idOf(r'$ring')}']);
  });

  test('presses for different calls before anyone handles calls all wait, '
      'the last of each call', () {
    notifications.callHandlers = null;
    for (final (action, callId) in [
      ('decline', r'$first'),
      ('answer', r'$second'),
      ('open', r'$first'),
      ('decline', r'$first'),
    ]) {
      expect(notifications.handleActivation(payloadOf(action, callId)), isTrue);
    }

    notifications.callHandlers = handlers;

    expect(
      pressed,
      unorderedEquals([r'decline $first', r'answer $second null']),
    );
  });

  test("a press goes only to the handlers of the toast's account, and waits "
      'while another account is in front', () async {
    await showRing();
    final answerA = _payloadIn(toasts.shown[idOf(r'$ring')]!, label: 'Answer');
    expect(answerA, contains('"accountId":"@a:x"'));

    // The user switched to B, whose alerts took over the handlers.
    front = '@b:x';
    final pressedForB = <String>[];
    notifications.callHandlers = CallNotificationHandlers(
      onOpened: (callId, _) => pressedForB.add('open $callId'),
      onAnswered: (callId, _) => pressedForB.add('answer $callId'),
      onDeclined: (callId) => pressedForB.add('decline $callId'),
    );
    expect(notifications.handleActivation(answerA), isTrue);
    expect(
      notifications.handleActivation(
        payloadOf('decline', r'$ring', account: '@b:x'),
      ),
      isTrue,
    );
    expect(pressedForB, [r'decline $ring']);
    expect(pressed, isEmpty);

    front = '@a:x';
    notifications.callHandlers = handlers;
    expect(pressed, [r'answer $ring null']);
    expect(pressedForB, [r'decline $ring']);
  });

  test(
    'closing a call takes back the toast of the account that showed it',
    () async {
      await showRing();
      front = '@b:x';
      notifications.callHandlers = handlers;

      await notifications.closeCall(r'$ring');
      await notifications.closeCall(r'$never');

      expect(toasts.log, [
        'show ${idOf(r'$ring')}',
        'cancel ${idOf(r'$ring')}',
        'cancel ${idOf(r'$never', account: '@b:x')}',
      ]);
    },
  );

  test('a press that started the app waits for the handlers of its own '
      'account, not of the account restored first', () {
    notifications.callHandlers = null;
    expect(
      notifications.handleActivation(payloadOf('answer', r'$ring')),
      isTrue,
    );

    front = '@b:x';
    final pressedForB = <String>[];
    notifications.callHandlers = CallNotificationHandlers(
      onOpened: (callId, _) => pressedForB.add('open $callId'),
      onAnswered: (callId, _) => pressedForB.add('answer $callId'),
      onDeclined: (callId) => pressedForB.add('decline $callId'),
    );
    expect(pressedForB, isEmpty);

    front = '@a:x';
    notifications.callHandlers = handlers;
    expect(pressed, [r'answer $ring null']);
  });
}
