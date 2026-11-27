import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:meteor/services/push/fcm_registration.dart';

export 'package:meteor_push/meteor_push.dart';

/// Available push transports. New transports (a plain background-sync
/// fallback, ...) are added here and get their own
/// [PushProvider] implementation; everything else in the app only talks to the
/// abstraction.
enum PushProviderKind {
  disabled(id: 'disabled'),
  fcm(id: 'fcm'),
  unifiedPush(id: 'unifiedpush');

  const PushProviderKind({required this.id});

  /// Stable identifier persisted in settings.
  final String id;

  bool get isSupportedOnThisPlatform {
    if (kIsWeb) {
      return this == disabled;
    }
    return switch (this) {
      disabled => true,
      fcm =>
        fcmTransport != null &&
            (Platform.isAndroid || Platform.isIOS || Platform.isMacOS),
      unifiedPush => Platform.isAndroid || Platform.isLinux,
    };
  }

  static List<PushProviderKind> get supportedOnThisPlatform =>
      values.where((kind) => kind.isSupportedOnThisPlatform).toList();

  /// FCM wherever it is available, otherwise no push at all.
  static PushProviderKind get platformDefault =>
      fcm.isSupportedOnThisPlatform ? fcm : disabled;
}
