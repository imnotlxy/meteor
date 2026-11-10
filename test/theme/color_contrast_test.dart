import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/theme/app_theme.dart';

/// WCAG AA for normal text, on every built-in accent in both modes.
void main() {
  const minimumTextContrast = 4.5;
  // WCAG AAA for text; scanners need a clear step between module and ground.
  const minimumQrCodeContrast = 7.0;

  final schemes = {
    for (final accent in AppAccentColor.values)
      for (final brightness in Brightness.values)
        for (final usePureBackground in [false, true])
          '${accent.id} ${brightness.name} pure=$usePureBackground':
              buildAppColorScheme(
                seedColor: accent.seedColor,
                brightness: brightness,
                usePureBackground: usePureBackground,
              ),
  };

  double contrast(Color a, Color b) {
    final luminances = [a.computeLuminance(), b.computeLuminance()]..sort();
    return (luminances.last + 0.05) / (luminances.first + 0.05);
  }

  schemes.forEach((name, colorScheme) {
    test('$name: mention text is readable on its pill', () {
      final regular = MentionColors.regular(colorScheme);
      final highlighted = MentionColors.highlighted(colorScheme);
      for (final (mention, bubble) in [
        (regular, colorScheme.primary),
        (regular, colorScheme.surfaceContainerHigh),
        (highlighted, colorScheme.tertiaryContainer),
      ]) {
        expect(
          contrast(
            mention.foreground,
            Color.alphaBlend(mention.background, bubble),
          ),
          greaterThanOrEqualTo(minimumTextContrast),
        );
      }
    });

    test('$name: text on a strong scrim is readable over a white image', () {
      final scrims = ScrimColors.from(colorScheme);
      final worstCase = Color.alphaBlend(scrims.strong, Colors.white);
      expect(
        contrast(scrims.onScrim, worstCase),
        greaterThanOrEqualTo(minimumTextContrast),
      );
    });

    test('$name: a QR code has dark modules on a light ground', () {
      final colors = QrCodeColors.from(colorScheme);
      expect(
        colors.module.computeLuminance(),
        lessThan(colors.background.computeLuminance()),
      );
      expect(
        contrast(colors.module, colors.background),
        greaterThanOrEqualTo(minimumQrCodeContrast),
      );
    });
  });
}
