import 'package:material_ui/material_ui.dart';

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

ThemeData buildAppTheme({
  required ColorScheme colorScheme,
  List<String>? fontFamilyFallback,
}) {
  const fieldRadius = BorderRadius.all(Radius.circular(12));

  return ThemeData(
    colorScheme: colorScheme,
    fontFamilyFallback: fontFamilyFallback,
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
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(20)),
      ),
    ),
    dividerTheme: DividerThemeData(color: colorScheme.outlineVariant),
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(borderRadius: fieldRadius),
    ),
    searchBarTheme: SearchBarThemeData(
      elevation: const WidgetStatePropertyAll(0),
      backgroundColor: WidgetStatePropertyAll(
        colorScheme.surfaceContainerHighest,
      ),
    ),
    popupMenuTheme: const PopupMenuThemeData(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
      ),
    ),
    menuTheme: const MenuThemeData(
      style: MenuStyle(
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(12)),
          ),
        ),
      ),
    ),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(12)),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: colorScheme.inverseSurface,
        borderRadius: const BorderRadius.all(Radius.circular(8)),
      ),
      textStyle: TextStyle(color: colorScheme.onInverseSurface),
    ),
  );
}
