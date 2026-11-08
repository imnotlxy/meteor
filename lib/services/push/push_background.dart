import 'dart:async';

import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_service.dart';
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
}) async {
  final push = PushMessage.fromData(data);
  if (push == null) {
    return;
  }

  final dataDir = await AppDataDirectory.resolve();
  final settings = AppSettingsController(dataDir: dataDir);
  await settings.load();
  if (!settings.notificationsEnabled ||
      (!standsInForProvider &&
          settings.pushProviderKind == PushProviderKind.disabled)) {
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

  final content = await fetch(waitForKey: false);
  final l10n = appLocalizationsFor(settings.language);
  Future<void> ring(PushNotificationContent content) => ringFromPush(
    content: content,
    dataDir: dataDir,
    accountId: push.accountId,
    l10n: l10n,
  );
  if (ringsInSystem(content)) {
    await ring(content);
    return;
  }
  await NotificationService.instance.setLocalizations(l10n);
  final moment = DateTime.now();
  final shown = _passes(content, settings);
  if (shown) {
    await NotificationService.instance.showMessage(
      _notificationOf(content, push, l10n, moment),
    );
  }
  if (content.awaitingKey) {
    // Not awaited: the platform runs handlers one by one and only hears of the
    // end of this one, and the key may never come. It goes on for as long as
    // the process does, which is all the warning Android gives.
    unawaited(
      _showWhenReadable(
        fetch(waitForKey: true),
        push,
        settings,
        l10n,
        moment,
        replaces: shown,
        ring: ring,
      ),
    );
  }
}

bool _passes(PushNotificationContent content, AppSettingsController settings) {
  if (!content.shouldDisplay) {
    return false;
  }
  return !settings.notifyMentionsOnly ||
      content.status != PushNotificationStatus.event ||
      content.isMention;
}

/// Before its key an event can't tell whether it mentions the user, so that
/// what was held back for that setting comes out here.
Future<void> _showWhenReadable(
  Future<PushNotificationContent> reading,
  PushMessage push,
  AppSettingsController settings,
  AppLocalizations l10n,
  DateTime moment, {
  required bool replaces,
  required Future<void> Function(PushNotificationContent content) ring,
}) async {
  final content = await reading;
  if (ringsInSystem(content)) {
    await ring(content);
    return;
  }
  if (content.awaitingKey ||
      content.status != PushNotificationStatus.event ||
      !_passes(content, settings)) {
    return;
  }
  final notification = _notificationOf(content, push, l10n, moment);
  await (replaces
      ? NotificationService.instance.replaceMessage(notification)
      : NotificationService.instance.showMessage(notification));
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
  line: NotificationLine(
    senderId: content.senderId ?? content.roomId,
    senderName: content.senderName ?? content.senderId ?? content.displayTitle,
    text: content.displayText(l10n),
    body: content.displayBody(l10n),
    timestamp: moment,
  ),
);
