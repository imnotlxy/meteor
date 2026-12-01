import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_locales.dart';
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
/// must not touch `MeteorNative`'s port-based API. Rust resolves the event
/// and says whether it shows and in which words, by the account's rules and
/// the device's notification settings; this presents it with the same local
/// notification plumbing as the in-app coordinator.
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

  // Rust words the notification, in the language of the settings or else
  // the first of these that the app has.
  tellNotificationLocales(PlatformDispatcher.instance.locales);
  final l10n = appLocalizationsFor(settings.language);
  await presentPush(
    push,
    fetch: fetch,
    notifications: NotificationService.instance,
    l10n: l10n,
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

const _appName = 'Meteor';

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
  required bool callsEnabled,
  required bool Function(PushNotificationContent content) ringsInSystem,
  required Future<void> Function(PushNotificationContent content) ring,
  void Function(Future<void> reading) readingLater = unawaited,
}) async {
  bool rings(PushNotificationContent content) =>
      callsEnabled && ringsInSystem(content);
  // Rust decides what shows and words it. Only a push it never answered is
  // told of in words from here: it came, and what it is of can't be known.
  final content = (await fetch(waitForKey: false))
      .orUnanswered(title: _appName, body: l10n.notificationGenericBody);
  if (rings(content)) {
    await ring(content);
    return;
  }
  await notifications.setLocalizations(l10n);
  // An invite has no moment of its own.
  final moment = content.timestamp ?? DateTime.now();
  final shown = content.shows ? _notificationOf(content, push, moment) : null;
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
        moment,
        shown: shown,
        ringsInSystem: rings,
        ring: ring,
      ),
    );
  }
}

/// Before its key an event can't tell whether it mentions the user, so that
/// what Rust held back for that setting comes out here. Nor whether it rings,
/// which the system tells of in place of what was [shown] of it, nor whether
/// it is anything to tell of at all: what was [shown] of a reaction, of a
/// verification request or of an event redacted since is taken back.
Future<void> _showWhenReadable(
  Future<PushNotificationContent> reading,
  PushMessage push,
  NotificationService notifications,
  DateTime moment, {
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
  if (!content.shows) {
    if (shown != null) {
      await notifications.withdrawMessage(shown);
    }
    return;
  }
  final notification = _notificationOf(content, push, moment);
  await (shown != null
      ? notifications.replaceMessage(notification)
      : notifications.showMessage(notification));
}

RoomNotification _notificationOf(
  PushNotificationContent content,
  PushMessage push,
  DateTime moment,
) => RoomNotification.of(content, accountId: push.accountId, moment: moment);
