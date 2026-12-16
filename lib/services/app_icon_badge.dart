import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:meteor/services/linux_launcher_badge.dart';

/// The number on the app's icon in the taskbar or launcher.
abstract interface class AppIconBadge {
  /// The platform's badge; platforms without one get a badge showing nothing.
  factory AppIconBadge.forPlatform() {
    if (kIsWeb) return const _NoAppIconBadge();
    if (Platform.isLinux) return LinuxLauncherBadge();
    return const _NoAppIconBadge();
  }

  /// Shows [count], or no badge at all for zero. [description] says what the
  /// number means, for platforms that hand it to assistive technology.
  ///
  /// A badge is cosmetic, so a failure to show it is not reported.
  Future<void> show(int count, {required String description});
}

class _NoAppIconBadge implements AppIconBadge {
  const _NoAppIconBadge();

  @override
  Future<void> show(int count, {required String description}) async {}
}
