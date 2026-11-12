/// What the app lock needs from the system: its fingerprint or face prompt,
/// and keeping the app's content out of the app switcher and off the screen
/// until the app has drawn anew. Android, iOS, macOS and Windows have the
/// prompt; GNU/Linux has none of this, and no channel.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// What the device unlocks with, for naming it the way its system does.
enum BiometricKind {
  /// Android does not tell fingerprint from face.
  biometrics,
  touchId,
  faceId,
  opticId,
  windowsHello,
}

/// How a request to prove who is holding the device ended.
enum BiometricOutcome {
  success,

  /// The user, or the system on their behalf, closed the prompt.
  cancelled,

  /// Not recognized, or locked after too many attempts.
  failed,

  /// Nothing is enrolled any more, or the hardware is gone.
  unavailable,
}

class MeteorAppLock {
  MeteorAppLock._();

  static const MethodChannel _channel = MethodChannel('cc.lxy.meteor/app_lock');

  static bool get isSupported =>
      !kIsWeb &&
      switch (defaultTargetPlatform) {
        TargetPlatform.android ||
        TargetPlatform.iOS ||
        TargetPlatform.macOS ||
        TargetPlatform.windows => true,
        TargetPlatform.linux || TargetPlatform.fuchsia => false,
      };

  /// What can unlock the app right now, or null when nothing is enrolled or
  /// the device has no such hardware.
  static Future<BiometricKind?> biometricKind() async {
    if (!isSupported) {
      return null;
    }
    final name = await _channel.invokeMethod<String>('biometricKind');
    return BiometricKind.values.asNameMap()[name];
  }

  /// Shows the system prompt. [reason] says what it is for; Android shows
  /// [cancelLabel] on the prompt's own button.
  static Future<BiometricOutcome> authenticate({
    required String reason,
    required String cancelLabel,
  }) async {
    if (!isSupported) {
      return BiometricOutcome.unavailable;
    }
    final name = await _channel.invokeMethod<String>('authenticate', {
      'reason': reason,
      'cancelLabel': cancelLabel,
    });
    return BiometricOutcome.values.asNameMap()[name] ??
        BiometricOutcome.unavailable;
  }

  /// Whether the system puts the app's last picture back on screen when the
  /// app returns, before the app has drawn again. There the plugin covers
  /// the app when it leaves, and only [showContent] takes the cover off.
  static bool get coversContent =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// Keeps what the app shows out of the app switcher, and covers the app
  /// from when it leaves the screen until [showContent]: Android leaves the
  /// thumbnail blank and covers the activity when it stops, iOS covers its
  /// windows whenever the app is not active. Desktop systems show live
  /// windows, where this does nothing.
  static Future<void> hideFromAppSwitcher(bool hidden) async {
    if (!isSupported) {
      return;
    }
    // Before the plugin can cover anything, so that no number is missed.
    _channel.setMethodCallHandler(_handle);
    await _channel.invokeMethod<void>('hideFromAppSwitcher', {
      'hidden': hidden,
    });
  }

  /// The number of the covering the plugin began last, null before the
  /// first. The app may leave and return again while frames are awaited, so
  /// read this when the app comes back and give it to [showContent] later.
  static int? get covering => _covering;
  static int? _covering;

  static Future<void> _handle(MethodCall call) async {
    if (call.method == 'covered') {
      _covering = call.arguments as int?;
    }
  }

  @visibleForTesting
  static void forgetCovering() => _covering = null;

  /// Takes the cover off, if the app is on screen and [covering] is still
  /// the latest. Call once the frame that may be seen is out.
  static Future<void> showContent({required int covering}) async {
    if (!coversContent) {
      return;
    }
    await _channel.invokeMethod<void>('showContent', {'covering': covering});
  }
}
