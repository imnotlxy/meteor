import 'package:material_ui/material_ui.dart';

/// Colors of what the user makes or picks rather than of the UI, which
/// therefore stay the same under every theme.
abstract final class ContentColors {
  static const doodlePalette = <Color>[
    Colors.black,
    Colors.white,
    Colors.red,
    Colors.orange,
    Colors.yellow,
    Colors.green,
    Colors.blue,
    Colors.purple,
  ];

  /// Only a mask's coverage matters, not its color.
  static const mask = Colors.black;

  /// The color a sender gave their text, from its 24-bit [rgb] value.
  static Color opaque(int rgb) => Color(0xFF000000 | rgb);

  /// A marker that stays readable on [color], which no theme role is paired
  /// with.
  static Color foregroundOn(Color color) {
    return switch (ThemeData.estimateBrightnessForColor(color)) {
      Brightness.dark => Colors.white,
      Brightness.light => Colors.black,
    };
  }
}
