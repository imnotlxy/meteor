import 'package:meteor/models/generated/desktop.g.dart';
import 'package:meteor/services/notification_target.dart';

export 'package:meteor/models/generated/desktop.g.dart';

/// What a room's notification on the Linux desktop leads to, as the taps of
/// every platform name it.
extension DesktopNotificationTargetOfApp on DesktopNotificationTarget {
  NotificationTarget get notificationTarget {
    final millis = timestampMillis;
    return NotificationTarget(
      accountId: accountId,
      roomId: roomId,
      eventId: eventId,
      timestamp: millis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(millis),
    );
  }
}
