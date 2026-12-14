import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Small iOS/macOS-only bridge (`cc.lxy.meteor/darwin_platform` in
/// `AppDelegate` / `MainFlutterWindow`) for capabilities Flutter plugins do
/// not cover: the App Group container shared with the share extension,
/// keeping the data directory out of backups, and the app icon badge.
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
