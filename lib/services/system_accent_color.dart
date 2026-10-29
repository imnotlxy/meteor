import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Reads the operating system's accent color through `dynamic_color`, used as
/// the theme seed when the user follows the system colors.
///
/// Android 12+ reports the wallpaper-derived palette; macOS and Windows report
/// their accent color. Elsewhere (older Android, iOS, Linux) there is none, and
/// the setting is hidden.
abstract final class SystemAccentColor {
  /// Tone 40 is the primary role of a light Material 3 scheme. Seeding
  /// [ColorScheme.fromSeed] with it keeps the system hue, so the result matches
  /// Android's default "tonal spot" scheme while still going through the same
  /// theme pipeline as the preset accent colors.
  static const _androidSeedTone = 40;

  /// The Linux plugin reads the xdg portal with a synchronous D-Bus call on the
  /// GTK main thread, which freezes the UI for up to 25 s when the portal does
  /// not answer, so Linux is left out until the portal is read asynchronously.
  static bool get isSupported => switch (defaultTargetPlatform) {
    TargetPlatform.android ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    _ => false,
  };

  static Future<Color?> load() async {
    if (!isSupported) {
      return null;
    }
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        final palette = await DynamicColorPlugin.getCorePalette();
        return palette == null
            ? null
            : Color(palette.primary.get(_androidSeedTone));
      }
      final color = await DynamicColorPlugin.getAccentColor();
      return color?.withAlpha(0xFF);
    } on PlatformException {
      // Treated like a platform without a system accent color.
    }
    return null;
  }
}
