import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/push/gateway_push.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor/services/push/push_notification_fetcher.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/push/push_ring.dart';

/// Handles the data of a push delivered while the app is not running, such as
/// an FCM data message on Android.
///
/// Runs on a dedicated background isolate, possibly in a fresh process, so it
/// must not touch `MeteorNative`'s port-based API. It resolves the event via
/// Rust and presents it with the same local notification plumbing as the
/// in-app coordinator, honouring the user's notification settings.
///
/// [standsInForProvider] is for the debug build's `DebugPushReceiver`, which
/// delivers pushes on devices where no provider can.
Future<void> handleBackgroundPush(
  Map<String, Object?> data, {
  bool standsInForProvider = false,
}) => _handle(
  PushMessage.fromData(data),
  isFromProvider: (kind) =>
      standsInForProvider || kind != PushProviderKind.disabled,
);

/// Handles the body of a UnifiedPush message, which a Matrix gateway forwards
/// as it got it from the homeserver, the way [handleBackgroundPush] handles
/// FCM's data.
Future<void> handleUnifiedPush(Uint8List content) => _handle(
  gatewayPushOf(content),
  isFromProvider: (kind) => kind == PushProviderKind.unifiedPush,
);

Future<void> _handle(
  PushMessage? push, {
  required bool Function(PushProviderKind kind) isFromProvider,
}) async {
  if (push == null) {
    return;
  }

  final dataDir = await AppDataDirectory.resolve();
  final settings = AppSettingsController(dataDir: dataDir);
  await settings.load();
  if (!settings.notificationsEnabled ||
      !isFromProvider(settings.pushProviderKind)) {
    return;
  }

  Future<PushNotificationContent> fetch({required bool waitForKey}) =>
      PushNotificationFetcher.fetch(
        dataDir: dataDir,
        accountId: push.accountId,
        roomId: push.roomId,
        eventId: push.eventId,
        waitForKey: waitForKey,
      );

  final l10n = appLocalizationsFor(settings.language);
  await presentPush(
    push,
    fetch: fetch,
    notifications: NotificationService.instance,
    l10n: l10n,
    mentionsOnly: settings.notifyMentionsOnly,
    callsEnabled: settings.callsEnabled,
    ringsInSystem: ringsInSystem,
    ring: (content) => ringFromPush(
      content: content,
      dataDir: dataDir,
      accountId: push.accountId,
      l10n: l10n,
    ),
  );
}

/// Tells of the event of [push] as what [fetch] reads of it says: a ring
/// where [ringsInSystem] while calls are on, a notification otherwise. An
/// event whose key is yet to come is told of again once it is readable, which
/// goes on in [readingLater] after this returns.
@visibleForTesting
Future<void> presentPush(
  PushMessage push, {
  required Future<PushNotificationContent> Function({required bool waitForKey})
  fetch,
  required NotificationService notifications,
  required AppLocalizations l10n,
  required bool mentionsOnly,
  required bool callsEnabled,
  required bool Function(PushNotificationContent content) ringsInSystem,
  required Future<void> Function(PushNotificationContent content) ring,
  void Function(Future<void> reading) readingLater = unawaited,
}) async {
  bool rings(PushNotificationContent content) =>
      callsEnabled && ringsInSystem(content);
  final content = await fetch(waitForKey: false);
  if (rings(content)) {
    await ring(content);
    return;
  }
  await notifications.setLocalizations(l10n);
  // An invite has no moment of its own.
  final moment = content.timestamp ?? DateTime.now();
  final shown = _passes(content, mentionsOnly: mentionsOnly)
      ? _notificationOf(content, push, l10n, moment)
      : null;
  if (shown != null) {
    await notifications.showMessage(shown);
  }
  if (content.awaitingKey) {
    // Not awaited: the platform runs handlers one by one and only hears of the
    // end of this one, and the key may never come. It goes on for as long as
    // the process does, which is all the warning Android gives.
    readingLater(
      _showWhenReadable(
        fetch(waitForKey: true),
        push,
        notifications,
        l10n,
        moment,
        mentionsOnly: mentionsOnly,
        shown: shown,
        ringsInSystem: rings,
        ring: ring,
      ),
    );
  }
}

bool _passes(PushNotificationContent content, {required bool mentionsOnly}) {
  if (!content.shouldDisplay) {
    return false;
  }
  return !mentionsOnly ||
      content.status != PushNotificationStatus.event ||
      content.isMention;
}

/// Before its key an event can't tell whether it mentions the user, so that
/// what was held back for that setting comes out here. Nor whether it rings,
/// which the system tells of in place of what was [shown] of it, nor whether
/// it is anything to tell of at all: what was [shown] of a reaction, of a
/// verification request or of an event redacted since is taken back.
Future<void> _showWhenReadable(
  Future<PushNotificationContent> reading,
  PushMessage push,
  NotificationService notifications,
  AppLocalizations l10n,
  DateTime moment, {
  required bool mentionsOnly,
  required RoomNotification? shown,
  required bool Function(PushNotificationContent content) ringsInSystem,
  required Future<void> Function(PushNotificationContent content) ring,
}) async {
  final content = await reading;
  if (ringsInSystem(content)) {
    if (shown != null) {
      await notifications.withdrawMessage(shown);
    }
    await ring(content);
    return;
  }
  // Nothing more is known than before: the key is still missing, or the
  // event could not be looked at again.
  if (content.awaitingKey || content.status == PushNotificationStatus.failed) {
    return;
  }
  if (!_passes(content, mentionsOnly: mentionsOnly)) {
    if (shown != null) {
      await notifications.withdrawMessage(shown);
    }
    return;
  }
  final notification = _notificationOf(content, push, l10n, moment);
  await (shown != null
      ? notifications.replaceMessage(notification)
      : notifications.showMessage(notification));
}

RoomNotification _notificationOf(
  PushNotificationContent content,
  PushMessage push,
  AppLocalizations l10n,
  DateTime moment,
) => RoomNotification(
  accountId: push.accountId,
  roomId: content.roomId,
  roomName: content.displayTitle,
  isDirect: content.isDirect,
  isMention: content.isMention,
  eventId: content.eventId,
  isUnreadable: content.isUnreadable,
  line: NotificationLine(
    senderId: content.senderId ?? content.roomId,
    senderName: content.senderName ?? content.senderId ?? content.displayTitle,
    text: content.displayText(l10n),
    body: content.displayBody(l10n),
    timestamp: moment,
    eventId: content.eventId,
  ),
);
