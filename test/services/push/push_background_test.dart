import 'dart:async';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/push/push_background.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor/services/push/push_provider.dart';

/// Writes down what a push asked of the notifications, in order.
class _Notifications implements NotificationService {
  _Notifications(this.log);

  final List<String> log;

  /// Holds `withdrawMessage` back while set.
  Completer<void>? withdrawGate;

  @override
  Future<void> setLocalizations(AppLocalizations l10n) async {}

  @override
  Future<void> showMessage(
    RoomNotification notification, {
    bool inPlaceOfWithdrawn = false,
  }) async => log.add('show ${notification.line.text}');

  @override
  Future<void> replaceMessage(RoomNotification notification) async =>
      log.add('replace ${notification.line.text}');

  @override
  Future<void> withdrawMessage(RoomNotification notification) async {
    await withdrawGate?.future;
    log.add('withdraw ${notification.line.text}');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const room = '!dm:x';
  const push = PushMessage(roomId: room, eventId: r'$call', accountId: 'a');
  final l10n = lookupAppLocalizations(const Locale('en'));
  late List<String> log;
  late _Notifications notifications;

  setUp(() {
    log = [];
    notifications = _Notifications(log);
  });

  PushNotificationContent unreadable() => const PushNotificationContent(
    status: PushNotificationStatus.event,
    roomId: room,
    eventId: r'$call',
    roomName: 'Bob',
    preview: MessagePreview(type: MessagePreviewType.unableToDecrypt),
    awaitingKey: true,
  );

  PushNotificationContent call(IncomingCallKind? kind) =>
      PushNotificationContent(
        status: PushNotificationStatus.event,
        roomId: room,
        eventId: r'$call',
        roomName: 'Bob',
        preview: const MessagePreview(type: MessagePreviewType.call),
        ringing: kind == null
            ? null
            : IncomingCall(
                roomId: room,
                eventId: r'$call',
                caller: '@bob:x',
                kind: kind,
                intent: CallIntent.audio,
                expiresAt: DateTime(2030),
              ),
      );

  /// Presents [push] with [read] as what its key brings, and waits for that
  /// too.
  Future<void> present(
    PushNotificationContent first,
    Future<PushNotificationContent> read, {
    bool callsEnabled = true,
  }) async {
    final later = <Future<void>>[];
    await presentPush(
      push,
      fetch: ({required waitForKey}) async => waitForKey ? read : first,
      notifications: notifications,
      l10n: l10n,
      mentionsOnly: false,
      callsEnabled: callsEnabled,
      ringsInSystem: (content) =>
          content.ringing?.kind == IncomingCallKind.ring,
      ring: (content) async => log.add('ring ${content.eventId}'),
      readingLater: later.add,
    );
    await Future.wait(later);
  }

  test('a ring its key shows takes back what was shown before it '
      'rings', () async {
    final gate = notifications.withdrawGate = Completer<void>();
    final presenting = present(
      unreadable(),
      Future.value(call(IncomingCallKind.ring)),
    );
    await pumpEventQueue();
    expect(log, ['show ${l10n.messagePreviewUnableToDecrypt}']);

    gate.complete();
    await presenting;

    expect(log, [
      'show ${l10n.messagePreviewUnableToDecrypt}',
      'withdraw ${l10n.messagePreviewUnableToDecrypt}',
      r'ring $call',
    ]);
  });

  test('a call whose key comes before the first reading only rings', () async {
    await present(
      call(IncomingCallKind.ring),
      Completer<PushNotificationContent>().future,
    );

    expect(log, [r'ring $call']);
  });

  test('with calls off, a ring is told of as a message, also once its key '
      'comes', () async {
    await present(
      call(IncomingCallKind.ring),
      Completer<PushNotificationContent>().future,
      callsEnabled: false,
    );
    await present(
      unreadable(),
      Future.value(call(IncomingCallKind.ring)),
      callsEnabled: false,
    );

    expect(log, isNot(contains(r'ring $call')));
    expect(log.first, startsWith('show '));
    expect(log, contains('show ${l10n.messagePreviewUnableToDecrypt}'));
  });

  test('a call that only notifies stays a message once readable', () async {
    await present(
      unreadable(),
      Future.value(call(IncomingCallKind.notification)),
    );

    expect(log, hasLength(2));
    expect(log.first, 'show ${l10n.messagePreviewUnableToDecrypt}');
    expect(log.last, startsWith('replace '));
    expect(log.last, isNot('replace ${l10n.messagePreviewUnableToDecrypt}'));
  });
}
