import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/theme/code_colors.dart';

/// Material 3 color scheme and component themes shared by the light and dark
/// app themes, so both modes get the same tonal surface hierarchy and shapes.

/// Builds the tonal scheme for [seedColor].
///
/// [usePureBackground] only replaces the base surface with white or black;
/// the container tones stay seed-tinted so panes, cards and bubbles still
/// separate from the background.
ColorScheme buildAppColorScheme({
  required Color seedColor,
  required Brightness brightness,
  required bool usePureBackground,
}) {
  final colorScheme = ColorScheme.fromSeed(
    seedColor: seedColor,
    brightness: brightness,
  );
  if (!usePureBackground) {
    return colorScheme;
  }

  return switch (brightness) {
    Brightness.light => colorScheme.copyWith(
      surface: Colors.white,
      surfaceBright: Colors.white,
      surfaceContainerLowest: Colors.white,
    ),
    Brightness.dark => colorScheme.copyWith(
      surface: Colors.black,
      surfaceDim: Colors.black,
      surfaceContainerLowest: Colors.black,
    ),
  };
}

/// Presence indicator colors. Green and amber are the conventional "online"
/// and "idle" signals across chat apps, which no [ColorScheme] role carries.
@immutable
class PresenceColors extends ThemeExtension<PresenceColors> {
  const PresenceColors({required this.online, required this.idle});

  static const light = PresenceColors(
    online: Color(0xFF2E9D4A),
    idle: Color(0xFFE09B00),
  );
  static const dark = PresenceColors(
    online: Color(0xFF5BD27A),
    idle: Color(0xFFFFC23D),
  );

  final Color online;
  final Color idle;

  static PresenceColors of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<PresenceColors>() ??
        switch (theme.brightness) {
          Brightness.light => light,
          Brightness.dark => dark,
        };
  }

  @override
  PresenceColors copyWith({Color? online, Color? idle}) {
    return PresenceColors(
      online: online ?? this.online,
      idle: idle ?? this.idle,
    );
  }

  @override
  PresenceColors lerp(PresenceColors? other, double t) {
    if (other == null) {
      return this;
    }
    return PresenceColors(
      online: Color.lerp(online, other.online, t)!,
      idle: Color.lerp(idle, other.idle, t)!,
    );
  }
}

/// Marks identities and devices the user has verified. Green is the
/// conventional "trusted" signal, which no [ColorScheme] role carries, and
/// `primary` would change meaning with the accent color.
@immutable
class TrustColors extends ThemeExtension<TrustColors> {
  const TrustColors({required this.verified});

  static const light = TrustColors(verified: Color(0xFF2E7D32));
  static const dark = TrustColors(verified: Color(0xFF7BD88F));

  final Color verified;

  static TrustColors of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<TrustColors>() ??
        switch (theme.brightness) {
          Brightness.light => light,
          Brightness.dark => dark,
        };
  }

  @override
  TrustColors copyWith({Color? verified}) {
    return TrustColors(verified: verified ?? this.verified);
  }

  @override
  TrustColors lerp(TrustColors? other, double t) {
    if (other == null) {
      return this;
    }
    return TrustColors(verified: Color.lerp(verified, other.verified, t)!);
  }
}

/// A mention pill's fill and text. They are a paired role, not a tint of the
/// bubble, so the text stays readable on any accent and in both modes.
@immutable
class MentionColors {
  const MentionColors({required this.background, required this.foreground});

  factory MentionColors.regular(ColorScheme colorScheme) {
    return MentionColors(
      background: colorScheme.primaryContainer,
      foreground: colorScheme.onPrimaryContainer,
    );
  }

  /// For bubbles on the tertiary container, where the regular pill would not
  /// stand out.
  factory MentionColors.highlighted(ColorScheme colorScheme) {
    return MentionColors(
      background: colorScheme.tertiary,
      foreground: colorScheme.onTertiary,
    );
  }

  final Color background;
  final Color foreground;
}

/// Scrims over content, which stay dark in both modes because they sit on
/// media of any brightness.
@immutable
class ScrimColors extends ThemeExtension<ScrimColors> {
  const ScrimColors({
    required this.dim,
    required this.strong,
    required this.onScrim,
  });

  /// Material's standard scrim opacity.
  static const _dimOpacity = 0.32;

  /// Dark enough for [onScrim] text to stay readable over a white image.
  static const _strongOpacity = 0.6;

  factory ScrimColors.from(ColorScheme colorScheme) {
    return ScrimColors(
      dim: colorScheme.scrim.withValues(alpha: _dimOpacity),
      strong: colorScheme.scrim.withValues(alpha: _strongOpacity),
      onScrim: Colors.white,
    );
  }

  /// Dims content that stays in the background.
  final Color dim;

  /// Backs controls and labels over media, and masks what a crop discards.
  final Color strong;

  /// Icons and text over media. Only [strong] guarantees their contrast, so
  /// text goes on that one.
  final Color onScrim;

  static ScrimColors of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<ScrimColors>() ??
        ScrimColors.from(theme.colorScheme);
  }

  @override
  ScrimColors copyWith({Color? dim, Color? strong, Color? onScrim}) {
    return ScrimColors(
      dim: dim ?? this.dim,
      strong: strong ?? this.strong,
      onScrim: onScrim ?? this.onScrim,
    );
  }

  @override
  ScrimColors lerp(ScrimColors? other, double t) {
    if (other == null) {
      return this;
    }
    return ScrimColors(
      dim: Color.lerp(dim, other.dim, t)!,
      strong: Color.lerp(strong, other.strong, t)!,
      onScrim: Color.lerp(onScrim, other.onScrim, t)!,
    );
  }
}

/// A QR code's modules and the quiet zone around them. Scanners expect dark
/// modules on a light ground, so the dark theme swaps the surface roles
/// instead of painting light modules on its dark surface.
@immutable
class QrCodeColors extends ThemeExtension<QrCodeColors> {
  const QrCodeColors({required this.module, required this.background});

  factory QrCodeColors.from(ColorScheme colorScheme) {
    final surface = colorScheme.surface;
    final onSurface = colorScheme.onSurface;
    final surfaceIsLight =
        surface.computeLuminance() > onSurface.computeLuminance();
    return surfaceIsLight
        ? QrCodeColors(module: onSurface, background: surface)
        : QrCodeColors(module: surface, background: onSurface);
  }

  final Color module;
  final Color background;

  static QrCodeColors of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<QrCodeColors>() ??
        QrCodeColors.from(theme.colorScheme);
  }

  @override
  QrCodeColors copyWith({Color? module, Color? background}) {
    return QrCodeColors(
      module: module ?? this.module,
      background: background ?? this.background,
    );
  }

  @override
  QrCodeColors lerp(QrCodeColors? other, double t) {
    if (other == null) {
      return this;
    }
    return QrCodeColors(
      module: Color.lerp(module, other.module, t)!,
      background: Color.lerp(background, other.background, t)!,
    );
  }
}

ThemeData buildAppTheme({required ColorScheme colorScheme, AppFonts? fonts}) {
  final appFonts = fonts ?? AppFonts.platformDefault();
  // The Material 3 shape scale: extra small for fields, menus and other small
  // surfaces, medium for cards.
  const extraSmallRadius = BorderRadius.all(Radius.circular(4));
  const mediumRadius = BorderRadius.all(Radius.circular(12));

  return ThemeData(
    colorScheme: colorScheme,
    extensions: [
      switch (colorScheme.brightness) {
        Brightness.light => PresenceColors.light,
        Brightness.dark => PresenceColors.dark,
      },
      switch (colorScheme.brightness) {
        Brightness.light => TrustColors.light,
        Brightness.dark => TrustColors.dark,
      },
      switch (colorScheme.brightness) {
        Brightness.light => CodeColors.light,
        Brightness.dark => CodeColors.dark,
      },
      ScrimColors.from(colorScheme),
      QrCodeColors.from(colorScheme),
      appFonts,
    ],
    fontFamily: appFonts.text,
    fontFamilyFallback: appFonts.fontFamilyFallback,
    scaffoldBackgroundColor: colorScheme.surface,
    canvasColor: colorScheme.surface,
    // Desktop defaults to compact density, which shrinks buttons and fields
    // below the Material 3 sizes and makes the UI feel cramped.
    visualDensity: VisualDensity.standard,
    appBarTheme: AppBarTheme(
      backgroundColor: colorScheme.surface,
      foregroundColor: colorScheme.onSurface,
      centerTitle: false,
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      color: colorScheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(borderRadius: mediumRadius),
    ),
    dividerTheme: DividerThemeData(color: colorScheme.outlineVariant),
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(borderRadius: extraSmallRadius),
    ),
    searchBarTheme: SearchBarThemeData(
      elevation: const WidgetStatePropertyAll(0),
      backgroundColor: WidgetStatePropertyAll(colorScheme.surfaceContainerHigh),
    ),
    popupMenuTheme: const PopupMenuThemeData(
      shape: RoundedRectangleBorder(borderRadius: extraSmallRadius),
    ),
    menuTheme: const MenuThemeData(
      style: MenuStyle(
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: extraSmallRadius),
        ),
      ),
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: extraSmallRadius),
    ),
    // The current spec's padding is sized for a 48dp indicator, and would
    // halve the 16dp spinners the app puts inside buttons and list rows.
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      // Deprecated only because false becomes the default; until then this is
      // the way to opt in.
      // ignore: deprecated_member_use
      year2023: false,
      circularTrackPadding: EdgeInsets.zero,
    ),
    // ignore: deprecated_member_use
    sliderTheme: const SliderThemeData(year2023: false),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: colorScheme.inverseSurface,
        borderRadius: extraSmallRadius,
      ),
      // A theme text style replaces the tooltip's default one, which would
      // otherwise carry the theme's fonts, e.g. the emoji fallback on Linux.
      textStyle: TextStyle(
        color: colorScheme.onInverseSurface,
        fontFamily: appFonts.text,
        fontFamilyFallback: appFonts.fontFamilyFallback,
      ),
    ),
  );
}
