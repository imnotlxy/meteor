import 'dart:async';
import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/darwin_call_notifications.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_target.dart';

import '../support/fake_darwin_notification_plugin.dart';

const _labels = CallNotificationLabels(
  open: 'Open',
  answer: 'Answer',
  decline: 'Decline',
);

int _idOf(String callId) => DarwinCallNotifications.notificationIdFor(callId);

class _Calls {
  _Calls({FakeDarwinNotificationPlugin? plugin})
    : plugin = plugin ?? FakeDarwinNotificationPlugin() {
    notifications =
        DarwinCallNotifications(
            plugin: this.plugin,
            ready: () async => log.add('ready'),
            registerCategory: ({required answer, required decline}) async =>
                log.add('category $answer/$decline'),
            removePushes: (eventId) async => log.add('remove pushes $eventId'),
          )
          ..callHandlers = CallNotificationHandlers(
            onOpened: (call, token) => log.add('open ${call.callId} $token'),
            onAnswered: (call, token) => log.add(
              'answer ${call.callId} of ${call.accountId} in ${call.roomId} '
              '$token',
            ),
            onDeclined: (call) => log.add('decline ${call.callId}'),
          );
  }

  final FakeDarwinNotificationPlugin plugin;
  final log = <String>[];
  late final DarwinCallNotifications notifications;

  Future<void> show(
    String callId, {
    bool ringsHere = true,
    CallNotificationLabels labels = _labels,
  }) => notifications.showCall(
    call: _notified(callId),
    title: 'Bob',
    body: 'Incoming voice call',
    labels: labels,
    ringsHere: ringsHere,
  );

  bool respond(
    String callId, {
    String? actionId,
    NotificationResponseType type =
        NotificationResponseType.selectedNotificationAction,
  }) => notifications.handleResponse(
    NotificationResponse(
      notificationResponseType: actionId == null
          ? NotificationResponseType.selectedNotification
          : type,
      id: _idOf(callId),
      actionId: actionId,
      payload: DarwinCallNotifications.payloadOf(_notified(callId)),
    ),
  );
}

NotifiedCall _notified(String callId) =>
    (accountId: '@me:x', roomId: '!room:x', callId: callId);

void main() {
  // The service registers the call category over a channel on a Mac host.
  TestWidgetsFlutterBinding.ensureInitialized();
  group('a ringing call', () {
    test('is shown with the buttons of the call category, and its push '
        'taken away', () async {
      final calls = _Calls();
      await calls.show(r'$ring');

      final shown = calls.plugin.delivered[_idOf(r'$ring')]!;
      expect(shown.title, 'Bob');
      expect(shown.body, 'Incoming voice call');
      final macOS = shown.details!.macOS!;
      expect(
        macOS.categoryIdentifier,
        DarwinCallNotifications.categoryIdentifier,
      );
      expect(macOS.presentSound, isFalse);
      expect(macOS.interruptionLevel, InterruptionLevel.timeSensitive);
      expect(DarwinCallNotifications.callIdOf(shown.payload), r'$ring');
      expect(calls.log, [
        'ready',
        'category Answer/Decline',
        r'remove pushes $ring',
      ]);
    });

    test('that the app does not ring for keeps the sound', () async {
      final calls = _Calls();
      await calls.show(r'$ring', ringsHere: false);
      final shown = calls.plugin.delivered[_idOf(r'$ring')]!;
      expect(shown.details!.macOS!.presentSound, isTrue);
    });

    test('registers the category again only when the labels change', () async {
      final calls = _Calls();
      await calls.show(r'$one');
      await calls.show(r'$two');
      await calls.show(
        r'$three',
        labels: const CallNotificationLabels(
          open: '打开',
          answer: '接听',
          decline: '拒绝',
        ),
      );
      expect(calls.log.where((entry) => entry.startsWith('category')), [
        'category Answer/Decline',
        'category 接听/拒绝',
      ]);
    });

    test('is taken back with its push', () async {
      final calls = _Calls();
      await calls.show(r'$ring');
      calls.log.clear();

      await calls.notifications.closeCall(r'$ring');

      expect(calls.plugin.delivered, isEmpty);
      expect(calls.log, ['ready', r'remove pushes $ring']);
    });

    test('taken back while it is shown does not stay', () async {
      final calls = _Calls();
      final gate = calls.plugin.showGate = Completer<void>();
      final showing = calls.show(r'$ring');
      final closing = calls.notifications.closeCall(r'$ring');
      gate.complete();
      await Future.wait([showing, closing]);

      expect(calls.plugin.delivered, isEmpty);
    });

    test('taken back before it is shown is not shown', () async {
      final calls = _Calls();
      final showing = calls.show(r'$ring');
      await calls.notifications.closeCall(r'$ring');
      await showing;

      expect(calls.plugin.log, isNot(contains('show ${_idOf(r'$ring')}')));
    });

    test('that may not be notified of is no error', () async {
      final calls = _Calls();
      calls.plugin.refusesToShow = true;
      await calls.show(r'$ring');
      expect(calls.plugin.delivered, isEmpty);
      expect(calls.log, isNot(contains(r'remove pushes $ring')));
    });

    test('closing a call never shown takes its push away', () async {
      final calls = _Calls();
      await calls.notifications.closeCall(r'$ring');
      expect(calls.plugin.log, isEmpty);
      expect(calls.log, ['ready', r'remove pushes $ring']);
    });
  });

  group('the buttons', () {
    test('answer, decline and open the call they are of', () async {
      final calls = _Calls();
      await calls.show(r'$ring');
      calls.log.clear();

      expect(calls.respond(r'$ring', actionId: 'call.answer'), isTrue);
      expect(calls.respond(r'$ring', actionId: 'call.decline'), isTrue);
      expect(calls.respond(r'$ring'), isTrue);

      expect(calls.log, [
        r'answer $ring of @me:x in !room:x null',
        r'decline $ring',
        r'open $ring null',
      ]);
    });

    test('of a dismissed notification do nothing', () async {
      final calls = _Calls();
      await calls.show(r'$ring');
      calls.log.clear();
      expect(
        calls.respond(
          r'$ring',
          actionId: 'x',
          type: NotificationResponseType.notificationDismissed,
        ),
        isTrue,
      );
      expect(calls.log, isEmpty);
    });

    test('of a call taken back are ignored', () async {
      final calls = _Calls();
      await calls.show(r'$ring');
      await calls.notifications.closeCall(r'$ring');
      calls.log.clear();

      expect(calls.respond(r'$ring', actionId: 'call.answer'), isTrue);
      expect(calls.log, isEmpty);
    });

    test('of a call this run has not shown are handed over, for the call '
        'to be found once it rings', () async {
      final calls = _Calls();
      expect(calls.respond(r'$earlier', actionId: 'call.decline'), isTrue);
      expect(calls.log, [r'decline $earlier']);
    });

    test('pressed while the app starts are kept until someone takes them, '
        'and handed over once', () async {
      final calls = _Calls();
      final handlers = calls.notifications.callHandlers;
      calls.notifications.callHandlers = null;

      expect(calls.respond(r'$ring', actionId: 'call.answer'), isTrue);
      expect(
        calls.respond(
          r'$ring',
          actionId: 'x',
          type: NotificationResponseType.notificationDismissed,
        ),
        isTrue,
      );
      expect(calls.log, isEmpty);

      calls.notifications.callHandlers = handlers;
      calls.notifications.callHandlers = handlers;
      expect(calls.log, [r'answer $ring of @me:x in !room:x null']);
    });

    test(
      'kept while the app starts are dropped once their call ends',
      () async {
        final calls = _Calls();
        final handlers = calls.notifications.callHandlers;
        calls.notifications.callHandlers = null;
        calls.respond(r'$ring', actionId: 'call.answer');
        await calls.notifications.closeCall(r'$ring');
        calls.log.clear();

        calls.notifications.callHandlers = handlers;
        expect(calls.log, isEmpty);
      },
    );

    test('name their call\'s account and room, which may be unknown', () {
      for (final call in [
        _notified(r'$ring'),
        (accountId: null, roomId: '!room:x', callId: r'$ring'),
      ]) {
        final payload = DarwinCallNotifications.payloadOf(call);
        expect(DarwinCallNotifications.notifiedCallOf(payload), call);
        expect(DarwinCallNotifications.callIdOf(payload), r'$ring');
      }
    });

    test('of other notifications are left to them', () {
      final calls = _Calls();
      final handled = calls.notifications.handleResponse(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotification,
          payload: const NotificationTarget(roomId: '!room:x').encode(),
        ),
      );
      expect(handled, isFalse);
    });
  });

  group('what an earlier run left', () {
    test('is taken back on start, unless the call still rings', () async {
      final plugin = FakeDarwinNotificationPlugin();
      final earlier = _Calls(plugin: plugin);
      await earlier.show(r'$gone');
      await earlier.show(r'$still');
      await plugin.show(id: 7, payload: '!room:x');

      final later = _Calls(plugin: plugin);
      plugin.log.clear();
      final started = later.notifications.start();
      await later.show(r'$still');
      await started;

      expect(plugin.delivered.keys, unorderedEquals([_idOf(r'$still'), 7]));
      expect(plugin.log, contains('cancel ${_idOf(r'$gone')}'));
      expect(plugin.log, isNot(contains('cancel ${_idOf(r'$still')}')));
    });
  });

  test('the identifiers match the runner', () {
    final swift = File('macos/Runner/CallAlerting.swift').readAsStringSync();
    expect(
      swift,
      contains(
        'static let identifier = "${DarwinCallNotifications.categoryIdentifier}"',
      ),
    );
    expect(
      swift,
      contains(
        'static let answerAction = "${DarwinCallNotifications.answerAction}"',
      ),
    );
    expect(
      swift,
      contains(
        'static let declineAction = "${DarwinCallNotifications.declineAction}"',
      ),
    );
  });

  test(
    'the notification service hands the responses of calls to them',
    () async {
      final plugin = FakeDarwinNotificationPlugin();
      final service = NotificationService.forTesting(
        plugin: plugin,
        avatars: NotificationAvatarLoader.instance,
        isMacOS: true,
      );
      final calls = service.darwinCallNotifications!;
      final log = <String>[];
      calls.callHandlers = CallNotificationHandlers(
        onOpened: (call, token) => log.add('open ${call.callId}'),
        onAnswered: (call, token) => log.add('answer ${call.callId}'),
        onDeclined: (call) => log.add('decline ${call.callId}'),
      );
      final taps = <NotificationTarget>[];
      final subscription = service.onNotificationTapped.listen(taps.add);
      addTearDown(subscription.cancel);
      await service.init();
      await calls.showCall(
        call: _notified(r'$ring'),
        title: 'Bob',
        body: 'Incoming voice call',
        labels: _labels,
        ringsHere: true,
      );

      plugin.onResponse!(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          actionId: DarwinCallNotifications.declineAction,
          payload: plugin.delivered.values.single.payload,
        ),
      );
      plugin.onResponse!(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotification,
          payload: const NotificationTarget(roomId: '!room:x').encode(),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(log, [r'decline $ring']);
      expect(taps.map((target) => target.roomId), ['!room:x']);
    },
  );

  test('other platforms have none', () {
    final service = NotificationService.forTesting(
      plugin: FakeDarwinNotificationPlugin(),
      avatars: NotificationAvatarLoader.instance,
      isMacOS: false,
    );
    expect(service.darwinCallNotifications, isNull);
  });
}
