/// The app's font families: the system text, emoji and monospace fonts.
///
/// On Linux they are resolved through fontconfig (`fc-match`) so the app uses
/// the same fonts as the desktop. Other platforms keep their default text font
/// and only name their color emoji font.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Font families shared through the theme, read with [AppFonts.of].
@immutable
class AppFonts extends ThemeExtension<AppFonts> {
  const AppFonts({this.text, required this.emoji, required this.monospace});

  /// The theme's main font family; `null` keeps the platform default.
  final String? text;

  /// The color emoji font, set explicitly on emoji spans.
  final String emoji;

  /// The font for code.
  final String monospace;

  /// The families before or without a fontconfig lookup.
  static AppFonts platformDefault([TargetPlatform? platform]) => AppFonts(
    emoji: _defaultEmojiFamily(platform ?? defaultTargetPlatform),
    monospace: 'monospace',
  );

  static AppFonts of(BuildContext context) =>
      Theme.of(context).extension<AppFonts>() ?? platformDefault();

  /// The emoji font is also the first fallback on Linux. Without it every
  /// emoji the text font lacks costs a fontconfig search on each layout,
  /// because the engine does not cache its emoji fallback.
  List<String>? get fontFamilyFallback =>
      defaultTargetPlatform == TargetPlatform.linux ? [emoji] : null;

  @override
  AppFonts copyWith({String? text, String? emoji, String? monospace}) {
    return AppFonts(
      text: text ?? this.text,
      emoji: emoji ?? this.emoji,
      monospace: monospace ?? this.monospace,
    );
  }

  @override
  AppFonts lerp(AppFonts? other, double t) => t < 0.5 ? this : other ?? this;

  @override
  bool operator ==(Object other) =>
      other is AppFonts &&
      other.text == text &&
      other.emoji == emoji &&
      other.monospace == monospace;

  @override
  int get hashCode => Object.hash(text, emoji, monospace);
}

String _defaultEmojiFamily(TargetPlatform platform) => switch (platform) {
  TargetPlatform.iOS || TargetPlatform.macOS => 'Apple Color Emoji',
  TargetPlatform.windows => 'Segoe UI Emoji',
  _ => 'Noto Color Emoji',
};

/// The fontconfig language for [locale], e.g. `zh-cn`.
///
/// fontconfig only understands `language-territory`, so a locale without a
/// territory (such as the app's `zh-Hans`) borrows it from the first system
/// locale of the same language.
String fontconfigLanguage(Locale locale, List<Locale> systemLocales) {
  final language = locale.languageCode.toLowerCase();
  final territory =
      locale.countryCode ??
      systemLocales
          .where((system) => system.languageCode == locale.languageCode)
          .map((system) => system.countryCode)
          .nonNulls
          .firstOrNull;
  return territory == null || territory.isEmpty
      ? language
      : '$language-${territory.toLowerCase()}';
}

/// Starts a process like [Process.start].
typedef ProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

/// How long a font query may take before the app starts with the defaults.
///
/// fc-match answers in milliseconds from the font cache. Without a usable
/// cache it scans every font file instead, and a stuck font directory can
/// keep it waiting forever, while the first frame waits on the result.
const fontQueryTimeout = Duration(seconds: 2);

/// Resolves the system fonts through fontconfig for [language], a fontconfig
/// language from [fontconfigLanguage].
///
/// The engine with fontconfig only accepts real family names (it rejects
/// fontconfig's weak alias matches), so the generic `sans-serif`, `emoji` and
/// `monospace` are resolved here. Each part falls back to
/// [AppFonts.platformDefault] when `fc-match` is missing, fails or does not
/// answer within [timeout]; a query that times out is killed.
Future<AppFonts> resolveLinuxFonts(
  String language, {
  ProcessStarter start = Process.start,
  Duration timeout = fontQueryTimeout,
}) async {
  Future<String?> family(String pattern) async {
    // fontconfig also prefers fonts for the languages of the process locale,
    // so a Chinese system would keep a CJK font first even for an English
    // app.
    final starting = start(
      'fc-match',
      ['-f', '%{family[0]}', pattern],
      environment: {'FC_LANG': language},
    );
    Process? started;
    Future<String?> query() async {
      final process = started = await starting;
      final output = process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      unawaited(process.stderr.drain<void>());
      final (exitCode, family) = await (process.exitCode, output).wait;
      final trimmed = family.trim();
      return exitCode == 0 && trimmed.isNotEmpty ? trimmed : null;
    }

    try {
      return await query().timeout(timeout);
    } on ProcessException {
      return null;
    } on TimeoutException {
      if (started case final process?) {
        process.kill(ProcessSignal.sigkill);
      } else {
        unawaited(
          starting.then(
            (process) => process.kill(ProcessSignal.sigkill),
            onError: (Object _) => false,
          ),
        );
      }
      return null;
    }
  }

  final defaults = AppFonts.platformDefault(TargetPlatform.linux);
  final (text, emoji, monospace) = await (
    family('sans-serif:lang=$language'),
    family('emoji'),
    family('monospace'),
  ).wait;
  return AppFonts(
    text: text,
    emoji: emoji ?? defaults.emoji,
    monospace: monospace ?? defaults.monospace,
  );
}
