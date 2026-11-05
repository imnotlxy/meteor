import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor/services/darwin_platform.dart';
import 'package:meteor/services/linux_launcher_badge.dart';

/// The number on the app's icon in the taskbar, launcher or Dock.
abstract interface class AppIconBadge {
  /// The platform's badge; platforms without one get a badge showing nothing.
  factory AppIconBadge.forPlatform() {
    if (kIsWeb) return const _NoAppIconBadge();
    if (Platform.isLinux) return LinuxLauncherBadge();
    if (Platform.isWindows) return const WindowsTaskbarBadge();
    if (DarwinPlatform.isSupported) return const _DarwinAppIconBadge();
    return const _NoAppIconBadge();
  }

  /// Whether pushes set this badge while the app is away. iOS and macOS apply
  /// the `badge` of a push themselves, without the app hearing of it.
  bool get isSetByPushes;

  /// Shows [count], or no badge at all for zero. [description] says what the
  /// number means, for platforms that hand it to assistive technology.
  ///
  /// A badge is cosmetic, so a failure to show it is not reported.
  Future<void> show(int count, {required String description});
}

class _NoAppIconBadge implements AppIconBadge {
  const _NoAppIconBadge();

  @override
  bool get isSetByPushes => false;

  @override
  Future<void> show(int count, {required String description}) async {}
}

class _DarwinAppIconBadge implements AppIconBadge {
  const _DarwinAppIconBadge();

  @override
  bool get isSetByPushes => true;

  @override
  Future<void> show(int count, {required String description}) =>
      DarwinPlatform.setBadgeCount(count);
}

/// The taskbar button's overlay icon, drawn by `TaskbarBadge` in the Windows
/// runner.
class WindowsTaskbarBadge implements AppIconBadge {
  const WindowsTaskbarBadge();

  static const _channel = MethodChannel('cc.lxy.meteor/taskbar_badge');

  /// The overlay is about 16 pixels wide, with no room for more digits.
  static const _largestExactCount = 99;

  @override
  bool get isSetByPushes => false;

  @override
  Future<void> show(int count, {required String description}) async {
    try {
      await _channel.invokeMethod<void>('show', {
        'label': switch (count) {
          0 => '',
          > _largestExactCount => '$_largestExactCount+',
          _ => '$count',
        },
        'description': description,
      });
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }
}
