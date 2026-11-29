import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Small iOS/macOS-only bridge (`cc.lxy.meteor/darwin_platform` in
/// `AppDelegate` / `MainFlutterWindow`) for capabilities Flutter plugins do
/// not cover: the App Group container shared with the notification service
/// extension, keeping the data directory out of backups, and the app icon
/// badge.
abstract final class DarwinPlatform {
  static const appGroupIdentifier = 'group.cc.lxy.meteor';

  static const _channel = MethodChannel('cc.lxy.meteor/darwin_platform');

  static bool get isSupported =>
      !kIsWeb && (Platform.isIOS || Platform.isMacOS);

  /// Path of the App Group container, or `null` when the entitlement is
  /// missing (e.g. an unsigned development build).
  static Future<String?> appGroupContainerPath() async {
    if (!isSupported) {
      return null;
    }
    try {
      return await _channel.invokeMethod<String>('appGroupContainerPath', {
        'appGroupIdentifier': appGroupIdentifier,
      });
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Keeps the directory at [path] and everything below it out of iCloud
  /// backups, device migration and Time Machine, creating it when missing.
  static Future<void> excludeFromBackup(String path) async {
    if (!isSupported) {
      return;
    }
    await _channel.invokeMethod<void>('excludeFromBackup', {'path': path});
  }

  static Future<void> setBadgeCount(int count) async {
    if (!isSupported) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('setBadgeCount', {'count': count});
    } on PlatformException {
      // Badge is cosmetic; never surface failures.
    } on MissingPluginException {
      // Same as above.
    }
  }

  /// Tells the app's delegate of notifications how a push shows while the
  /// app is in front, by the rules the app's own notifications go by: none
  /// unless [notifies], none of [openRoomId], and only for [accountId].
  static Future<void> setForegroundRule({
    required bool notifies,
    required String? openRoomId,
    required String? accountId,
  }) async {
    if (!isSupported) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('setForegroundRule', {
        'notifies': notifies,
        'openRoomId': ?openRoomId,
        'accountId': ?accountId,
      });
    } on PlatformException {
      // The system's own way of showing pushes stays.
    } on MissingPluginException {
      // Same as above.
    }
  }

  /// Removes delivered remote (push) notifications for [roomId] of
  /// [accountId]. Pushes are presented by the system rather than
  /// `flutter_local_notifications`, so they are matched by the
  /// `threadIdentifier` / `room_id` the gateway and notification service
  /// extension attach, and by the account their pusher names. Without
  /// [accountId] those of every account go.
  static Future<void> removeDeliveredNotifications(
    String roomId, {
    required String? accountId,
  }) async {
    if (!isSupported) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('removeDeliveredNotifications', {
        'roomId': roomId,
        'accountId': ?accountId,
      });
    } on PlatformException {
      // Stale notifications are cosmetic; never surface failures.
    } on MissingPluginException {
      // Same as above.
    }
  }

  /// Removes the delivered pushes of [eventId], which the notification
  /// service extension showed while the app showed its own notification.
  static Future<void> removeDeliveredEventNotifications(String eventId) async {
    if (!isSupported) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('removeDeliveredEventNotifications', {
        'eventId': eventId,
      });
    } on PlatformException {
      // Stale notifications are cosmetic; never surface failures.
    } on MissingPluginException {
      // Same as above.
    }
  }

  /// Registers the category of the notifications of ringing calls, with
  /// buttons labelled [answer] and [decline]; macOS only.
  static Future<void> setCallNotificationCategory({
    required String answer,
    required String decline,
  }) async {
    if (kIsWeb || !Platform.isMacOS) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('setCallNotificationCategory', {
        'answer': answer,
        'decline': decline,
      });
    } on PlatformException {
      // Without it the notification still shows, without buttons.
    } on MissingPluginException {
      // Same as above.
    }
  }
}
