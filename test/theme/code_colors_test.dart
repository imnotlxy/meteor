import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/theme/code_colors.dart';

/// Highlighted code stays readable on the code block of every kind of
/// bubble, on every built-in accent in both modes.
void main() {
  // WCAG AA for normal text, where most code is read.
  const minimumIncomingContrast = 4.5;
  // WCAG AA for large text. Plain text on the code block of an own bubble
  // barely reaches 4.5 itself, which leaves no room for hues above it.
  const minimumContrast = 3.0;
  // The tint `_paintCodeBlocks` lays over the bubble.
  const codeBlockTint = 0.15;

  double contrast(Color a, Color b) {
    final luminances = [a.computeLuminance(), b.computeLuminance()]..sort();
    return (luminances.last + 0.05) / (luminances.first + 0.05);
  }

  for (final accent in AppAccentColor.values) {
    for (final brightness in Brightness.values) {
      final colorScheme = buildAppColorScheme(
        seedColor: accent.seedColor,
        brightness: brightness,
        usePureBackground: false,
      );
      final colors = buildAppTheme(colorScheme: colorScheme)
          .extension<CodeColors>()!;
      for (final (kind, bubble, foreground, minimum) in [
        ('an own', colorScheme.primary, colorScheme.onPrimary, minimumContrast),
        (
          'an incoming',
          colorScheme.surfaceContainerHigh,
          colorScheme.onSurface,
          minimumIncomingContrast,
        ),
        (
          'a highlighted',
          colorScheme.tertiaryContainer,
          colorScheme.onTertiaryContainer,
          minimumContrast,
        ),
      ]) {
        test('${accent.id} ${brightness.name}: code is readable in '
            '$kind bubble', () {
          final ground = Color.alphaBlend(
            foreground.withValues(alpha: codeBlockTint),
            bubble,
          );
          final palette = colors.on(foreground);
          for (final token in CodeToken.values) {
            expect(
              contrast(palette.of(token), ground),
              greaterThanOrEqualTo(minimum),
              reason: token.name,
            );
          }
        });
      }
    }
  }

  test('each mode has a palette for dark and for light text', () {
    for (final colors in [CodeColors.light, CodeColors.dark]) {
      expect(colors.on(Colors.white), same(colors.onDark));
      expect(colors.on(Colors.black), same(colors.onLight));
    }
  });
}
