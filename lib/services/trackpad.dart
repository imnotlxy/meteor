import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor/services/linux_window_frame.dart';

/// What the runners add to Flutter's view of the trackpad: on X11 the kind of
/// display, and on macOS the haptics (`cc.lxy.meteor/trackpad` in
/// `macos/Runner/MainFlutterWindow.swift`).
abstract final class Trackpad {
  static const _channel = MethodChannel('cc.lxy.meteor/trackpad');

  /// Whether a pan starts and ends with the fingers on the trackpad. X11
  /// scroll events carry no such phases, so GDK can only take a zero delta for
  /// an end, and a gesture that commits on lifting the fingers can't rely on
  /// it.
  static bool get reportsGesturePhases =>
      LinuxWindowFrame.state.value?.isX11 != true;

  /// A tap felt through a Force Touch trackpad; nothing on other hardware.
  static Future<void> playAlignmentHaptic() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('playAlignmentHaptic');
    } on MissingPluginException {
      // No runner under `flutter test`.
    }
  }
}
