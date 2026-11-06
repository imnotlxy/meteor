import 'dart:ui' show Brightness;

/// What the chat timeline shows behind its messages.
sealed class ChatBackground {
  const ChatBackground();

  /// `null` for a value this version cannot show, such as one written by a
  /// later version.
  static ChatBackground? fromJson(Object? json) {
    if (json is! Map<String, Object?>) {
      return null;
    }
    return switch (json) {
      {'kind': 'none'} => const PlainChatBackground(),
      {'kind': 'preset', 'id': final String id} =>
        ChatBackgroundPreset.values
            .where((preset) => preset.id == id)
            .map(PresetChatBackground.new)
            .firstOrNull,
      {'kind': 'image', 'file': final String file} => ImageChatBackground(
        file,
        darkScrim: ImageChatBackground._scrimFrom(
          json[ImageChatBackground._darkScrimKey],
          ImageChatBackground.defaultDarkScrim,
        ),
        lightScrim: ImageChatBackground._scrimFrom(
          json[ImageChatBackground._lightScrimKey],
          ImageChatBackground.defaultLightScrim,
        ),
      ),
      _ => null,
    };
  }

  Map<String, Object?> toJson();
}

/// The plain theme surface.
final class PlainChatBackground extends ChatBackground {
  const PlainChatBackground();

  @override
  Map<String, Object?> toJson() => {'kind': 'none'};

  @override
  bool operator ==(Object other) => other is PlainChatBackground;

  @override
  int get hashCode => (PlainChatBackground).hashCode;
}

final class PresetChatBackground extends ChatBackground {
  const PresetChatBackground(this.preset);

  final ChatBackgroundPreset preset;

  @override
  Map<String, Object?> toJson() => {'kind': 'preset', 'id': preset.id};

  @override
  bool operator ==(Object other) =>
      other is PresetChatBackground && other.preset == preset;

  @override
  int get hashCode => preset.hashCode;
}

/// An image the user chose, kept as [file] in the account's background
/// directory, with how much a scrim covers it in either brightness. Each image
/// keeps its own, as how much it needs depends on the image; and either
/// brightness its own, as they cover it with opposite colors.
final class ImageChatBackground extends ChatBackground {
  const ImageChatBackground(
    this.file, {
    this.darkScrim = defaultDarkScrim,
    this.lightScrim = defaultLightScrim,
  });

  /// The opacity of the theme's strong scrim, which keeps text on it readable
  /// over a white image.
  static const defaultDarkScrim = 0.6;

  /// Sender names have no surface of their own, and a dark image needs about
  /// this much for dark text to show on it.
  static const defaultLightScrim = 0.5;

  /// Beyond this the image could as well be gone.
  static const maxScrim = 0.9;

  static const _darkScrimKey = 'darkScrim';
  static const _lightScrimKey = 'lightScrim';

  final String file;
  final double darkScrim;
  final double lightScrim;

  double scrimFor(Brightness brightness) => switch (brightness) {
    Brightness.dark => darkScrim,
    Brightness.light => lightScrim,
  };

  ImageChatBackground withScrim(double scrim, Brightness brightness) =>
      ImageChatBackground(
        file,
        darkScrim: brightness == Brightness.dark ? scrim : darkScrim,
        lightScrim: brightness == Brightness.light ? scrim : lightScrim,
      );

  static double _scrimFrom(Object? json, double fallback) =>
      json is num ? json.toDouble().clamp(0, maxScrim) : fallback;

  @override
  Map<String, Object?> toJson() => {
    'kind': 'image',
    'file': file,
    _darkScrimKey: darkScrim,
    _lightScrimKey: lightScrim,
  };

  @override
  bool operator ==(Object other) =>
      other is ImageChatBackground &&
      other.file == file &&
      other.darkScrim == darkScrim &&
      other.lightScrim == lightScrim;

  @override
  int get hashCode => Object.hash(file, darkScrim, lightScrim);
}

/// Backgrounds derived from the theme, so they follow the accent color and
/// the brightness.
enum ChatBackgroundPreset {
  neutral('neutral', isGradient: false),
  primary('primary', isGradient: false),
  secondary('secondary', isGradient: false),
  tertiary('tertiary', isGradient: false),
  primaryToTertiary('primaryToTertiary', isGradient: true),
  secondaryToPrimary('secondaryToPrimary', isGradient: true),
  tertiaryToSecondary('tertiaryToSecondary', isGradient: true),
  neutralToSecondary('neutralToSecondary', isGradient: true);

  const ChatBackgroundPreset(this.id, {required this.isGradient});

  /// The value persisted in the account's background settings.
  final String id;
  final bool isGradient;
}
