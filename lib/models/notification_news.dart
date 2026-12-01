import 'package:meteor/models/json.dart';
import 'package:meteor/services/push/push_notification_content.dart';

/// Mirrors `NotificationActionData` in `native/meteor-dto/src/push.rs`.
enum NotificationAction { tell, replace, withdraw }

/// What sync brought that is to be told of, or taken back, decoded from
/// `NotificationNewsData`: Rust judged the event and worded it, and
/// [notification] is all that shows of it.
class NotificationNews {
  const NotificationNews({required this.action, required this.notification});

  factory NotificationNews.fromJson(JsonMap json) => NotificationNews(
    action: enumFromJson(NotificationAction.values, json.string('action')),
    notification: PushNotificationContent.fromJson(
      json.mapOrNull('notification')!,
    ),
  );

  /// [NotificationAction.tell] for an event nothing told of before,
  /// [NotificationAction.replace] for one told of that reads differently now
  /// (it got its key, or its call started or stopped ringing), and
  /// [NotificationAction.withdraw] for one that is nothing to tell of after
  /// all.
  final NotificationAction action;
  final PushNotificationContent notification;
}
