/// Entry points to the app's localized strings, for widgets as well as code
/// that runs outside the widget tree (notifications, push, the header bar).
library;

import 'dart:ui' show PlatformDispatcher;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/app_localizations.dart';

export 'package:meteor/l10n/app_localizations.dart';

/// Uses the Material localizations of `material_ui` rather than those of
/// `flutter_localizations`, which target `package:flutter/material.dart`.
const appLocalizationsDelegates = <LocalizationsDelegate<Object?>>[
  AppLocalizations.delegate,
  ...GlobalMaterialLocalizations.delegates,
];

extension AppLocalizationsContext on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this);
}

/// Locales the app can display. The translation is in `app_zh.arb`, as
/// gen-l10n wants a base-language file for `zh_Hans`, which inherits all of
/// it. Bare `zh` is left out on purpose, so that every Chinese system locale
/// resolves to `zh_Hans` and text is shaped with Simplified Chinese glyphs.
const appSupportedLocales = <Locale>[
  Locale('en'),
  Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
];

/// The locale the app displays for [language], resolved against the system
/// locales the same way [MaterialApp] does by default.
Locale resolveAppLocale(AppLanguage language, [List<Locale>? systemLocales]) {
  return language.locale ??
      basicLocaleListResolution(
        systemLocales ?? PlatformDispatcher.instance.locales,
        appSupportedLocales,
      );
}

/// Strings for code without a [BuildContext], in the same language as the UI.
AppLocalizations appLocalizationsFor(AppLanguage language) =>
    lookupAppLocalizations(resolveAppLocale(language));
