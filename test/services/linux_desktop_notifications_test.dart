import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/linux_desktop_notifications.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

/// What the Dart side of Linux's notifications does with what Rust tells of
/// a call's notification; how Rust shows them is tested in
/// `native/meteor-dbus/src/server_tests.rs` and `portal_tests.rs`.
void main() {
  late FakeNative native;
  late LinuxDesktopNotifications notifications;
  late List<String> events;
  late List<NotifiedCall> pressed;

  CallNotificationHandlers handlers() => CallNotificationHandlers(
    onOpened: (call, token) {
      pressed.add(call);
      events.add('open ${call.callId} $token');
    },
    onAnswered: (call, token) {
      pressed.add(call);
      events.add('answer ${call.callId} $token');
    },
    onDeclined: (call) {
      pressed.add(call);
      events.add('decline ${call.callId}');
    },
  );

  setUp(() async {
    native = FakeNative(responses: {'desktop_show_call': true});
    MeteorNative.instanceForTesting = native;
    events = [];
    pressed = [];
    notifications = LinuxDesktopNotifications()..callHandlers = handlers();
    await notifications.start('/data', const LinuxNotificationHandlers());
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> press(
    String callId,
    String press, {
    String? token,
    String? accountId = '@me:localhost',
  }) async {
    native.emit('desktop_call_pressed', {
      'accountId': accountId,
      'roomId': '!b:localhost',
      'callId': callId,
      'press': press,
      'activationToken': token,
    });
    await pumpEventQueue();
  }

  test(
    'shows a call with labelled buttons, and says whether it is up',
    () async {
      final shown = await notifications.showCall(
        call: (
          accountId: '@me:localhost',
          roomId: '!b:localhost',
          callId: r'$ring',
        ),
        title: 'Bob',
        body: 'Incoming voice call',
        labels: const CallNotificationLabels(
          open: 'Open',
          answer: 'Answer',
          decline: 'Decline',
        ),
        ringsHere: true,
      );

      expect(shown, isTrue);
      expect(native.argsOf('desktop_show_call').single, {
        'accountId': '@me:localhost',
        'roomId': '!b:localhost',
        'callId': r'$ring',
        'title': 'Bob',
        'body': 'Incoming voice call',
        'labels': {'open': 'Open', 'answer': 'Answer', 'decline': 'Decline'},
        'ringsHere': true,
      });
    },
  );

  test('a call the desktop could not take is not up', () async {
    native.responses['desktop_show_call'] = FakeNative.notFaked;

    final shown = await notifications.showCall(
      call: (accountId: null, roomId: '!b:localhost', callId: r'$ring'),
      title: 'Bob',
      body: 'Incoming voice call',
      labels: const CallNotificationLabels(
        open: 'Open',
        answer: 'Answer',
        decline: 'Decline',
      ),
      ringsHere: false,
    );

    expect(shown, isFalse);
  });

  test('the buttons answer and decline, with the activation token', () async {
    await press(r'$two', 'answer', token: 'token-2');
    await press(r'$one', 'decline');
    await press(r'$one', 'open', token: 'token-1');

    expect(events, [
      r'answer $two token-2',
      r'decline $one',
      r'open $one token-1',
    ]);
  });

  test('a press names the account and room of the call', () async {
    await press(r'$ring', 'answer', accountId: '@other:x');

    expect(pressed, [
      (accountId: '@other:x', roomId: '!b:localhost', callId: r'$ring'),
    ]);
  });

  test('a press while nobody handles them waits for the next handlers, '
      'as those of the account switched to', () async {
    notifications.callHandlers = null;

    await press(r'$ring', 'decline');
    expect(events, isEmpty);

    notifications.callHandlers = handlers();
    expect(events, [r'decline $ring']);
  });

  test('takes a call back by its ID', () async {
    await notifications.closeCall(r'$ring');

    expect(native.argsOf('desktop_close_call'), [
      {'callId': r'$ring'},
    ]);
  });

  test('what is asked before the desktop is started waits for it, in the '
      'order it was asked', () async {
    final starting = Completer<void>();
    native = FakeNative(responses: {'desktop_show_call': true})
      ..gates['desktop_notifications_start'] = starting;
    MeteorNative.instanceForTesting = native;
    final early = LinuxDesktopNotifications();
    final started = early.start('/data', const LinuxNotificationHandlers());

    final shown = early.showCall(
      call: (
        accountId: '@me:localhost',
        roomId: '!b:localhost',
        callId: r'$ring',
      ),
      title: 'Bob',
      body: 'Incoming voice call',
      labels: const CallNotificationLabels(
        open: 'Open',
        answer: 'Answer',
        decline: 'Decline',
      ),
      ringsHere: true,
    );
    final closed = early.closeCall(r'$ring');
    await pumpEventQueue();
    expect(native.commandNames, ['desktop_notifications_start']);

    starting.complete();
    await started;
    await closed;

    expect(await shown, isTrue);
    expect(native.commandNames, [
      'desktop_notifications_start',
      'desktop_show_call',
      'desktop_close_call',
    ]);
  });

  test('a hub that fails takes nothing down with it', () async {
    native = FakeNative(failUnanswered: true);
    MeteorNative.instanceForTesting = native;

    await notifications.closeCall(r'$ring');
    await notifications.closeAll();
    await notifications.close('!a:localhost');
  });
}
