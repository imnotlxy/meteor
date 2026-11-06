import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/notification_conversation.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor/services/push/push_notification_fetcher.dart';
import 'package:meteor/services/push/push_provider.dart';

/// Handles the data of a push delivered while the app is not running, such as
/// an FCM data message on Android.
///
/// Runs on a dedicated background isolate, possibly in a fresh process, so it
/// must not touch `MeteorNative`'s port-based API. It resolves the event via
/// Rust and presents it with the same local notification plumbing as the
/// in-app coordinator, honouring the user's notification settings.
Future<void> handleBackgroundPush(Map<String, Object?> data) async {
  final push = PushMessage.fromData(data);
  if (push == null) {
    return;
  }

  final dataDir = await AppDataDirectory.resolve();
  final settings = AppSettingsController(dataDir: dataDir);
  await settings.load();
  if (!settings.notificationsEnabled ||
      settings.pushProviderKind == PushProviderKind.disabled) {
    return;
  }

  final content = await PushNotificationFetcher.fetch(
    dataDir: dataDir,
    accountId: push.accountId,
    roomId: push.roomId,
    eventId: push.eventId,
  );
  if (!content.shouldDisplay) {
    return;
  }
  if (settings.notifyMentionsOnly &&
      content.status == PushNotificationStatus.event &&
      !content.isMention) {
    return;
  }

  final l10n = appLocalizationsFor(settings.language);
  await NotificationService.instance.setLocalizations(l10n);
  await NotificationService.instance.showMessage(
    RoomNotification(
      accountId: push.accountId,
      roomId: content.roomId,
      roomName: content.displayTitle,
      isDirect: content.isDirect,
      isMention: content.isMention,
      eventId: content.eventId,
      line: NotificationLine(
        senderId: content.senderId ?? content.roomId,
        senderName:
            content.senderName ?? content.senderId ?? content.displayTitle,
        text: content.displayText(l10n),
        body: content.displayBody(l10n),
        timestamp: DateTime.now(),
      ),
    ),
  );
}
