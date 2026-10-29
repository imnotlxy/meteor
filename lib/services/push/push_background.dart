import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/push/fcm_push_provider.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor/services/push/push_notification_fetcher.dart';
import 'package:meteor/services/push/push_provider.dart';

/// Android background entry point for FCM data messages.
///
/// Runs on a dedicated background isolate, possibly in a fresh process, so it
/// must not touch `MeteorNative`'s port-based API. It resolves the event via
/// Rust and presents it with the same local notification plumbing as the
/// in-app coordinator, honouring the user's notification settings.
@pragma('vm:entry-point')
Future<void> handleBackgroundPushMessage(RemoteMessage message) async {
  final push = PushMessage.fromData(message.data);
  if (push == null) {
    return;
  }

  await FcmPushProvider.ensureFirebaseInitialized();

  final dataDir = await AppDataDirectory.resolve();
  final settings = AppSettingsController(dataDir: dataDir);
  await settings.load();
  if (!settings.notificationsEnabled ||
      settings.pushProviderKind == PushProviderKind.disabled) {
    return;
  }

  final content = await PushNotificationFetcher.fetch(
    dataDir: dataDir,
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
    roomId: content.roomId,
    roomName: content.displayTitle,
    body: content.displayBody(l10n),
    isMention: content.isMention,
  );
}
