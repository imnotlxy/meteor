import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/system_accent_color.dart';

/// Describes one selectable application accent color.
class AppAccentColor {
  const AppAccentColor({required this.id, required this.seedColor});

  final String id;
  final Color seedColor;

  String label(AppLocalizations l10n) => switch (id) {
    'red' => l10n.accentColorRed,
    'rose' => l10n.accentColorRose,
    'pink' => l10n.accentColorPink,
    'purple' => l10n.accentColorPurple,
    'violet' => l10n.accentColorViolet,
    'indigo' => l10n.accentColorIndigo,
    'blue' => l10n.accentColorBlue,
    'sky' => l10n.accentColorSky,
    'cyan' => l10n.accentColorCyan,
    'teal' => l10n.accentColorTeal,
    'green' => l10n.accentColorGreen,
    'lime' => l10n.accentColorLime,
    'amber' => l10n.accentColorAmber,
    'orange' => l10n.accentColorOrange,
    'deepOrange' => l10n.accentColorDeepOrange,
    'slate' => l10n.accentColorSlate,
    _ => id,
  };

  static const red = AppAccentColor(id: 'red', seedColor: Color(0xFFD32F2F));
  static const rose = AppAccentColor(id: 'rose', seedColor: Color(0xFFC2185B));
  static const pink = AppAccentColor(id: 'pink', seedColor: Color(0xFFEC407A));
  static const purple = AppAccentColor(
    id: 'purple',
    seedColor: Color(0xFF7B1FA2),
  );
  static const violet = AppAccentColor(
    id: 'violet',
    seedColor: Color(0xFF5E35B1),
  );
  static const indigo = AppAccentColor(
    id: 'indigo',
    seedColor: Color(0xFF3949AB),
  );
  static const blue = AppAccentColor(id: 'blue', seedColor: Color(0xFF1976D2));
  static const sky = AppAccentColor(id: 'sky', seedColor: Color(0xFF0288D1));
  static const cyan = AppAccentColor(id: 'cyan', seedColor: Color(0xFF0097A7));
  static const teal = AppAccentColor(id: 'teal', seedColor: Color(0xFF00897B));
  static const green = AppAccentColor(
    id: 'green',
    seedColor: Color(0xFF388E3C),
  );
  static const lime = AppAccentColor(id: 'lime', seedColor: Color(0xFF7CB342));
  static const amber = AppAccentColor(
    id: 'amber',
    seedColor: Color(0xFFFFB300),
  );
  static const orange = AppAccentColor(
    id: 'orange',
    seedColor: Color(0xFFF57C00),
  );
  static const deepOrange = AppAccentColor(
    id: 'deepOrange',
    seedColor: Color(0xFFE64A19),
  );
  static const slate = AppAccentColor(
    id: 'slate',
    seedColor: Color(0xFF546E7A),
  );

  static const values = [
    red,
    rose,
    pink,
    purple,
    violet,
    indigo,
    blue,
    sky,
    cyan,
    teal,
    green,
    lime,
    amber,
    orange,
    deepOrange,
    slate,
  ];

  static AppAccentColor byId(String? id) {
    for (final accentColor in values) {
      if (accentColor.id == id) {
        return accentColor;
      }
    }
    return blue;
  }
}

/// The user's preferred UI language.
enum AppLanguage {
  system('system', null),
  english('en', Locale('en')),
  simplifiedChinese(
    'zh_Hans',
    Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
  );

  const AppLanguage(this.id, this.locale);

  /// The value persisted in the settings file.
  final String id;

  /// `null` follows the system locales.
  final Locale? locale;

  static AppLanguage byId(Object? id) {
    for (final language in values) {
      if (language.id == id) {
        return language;
      }
    }
    return system;
  }
}

/// Loads, exposes, and persists user-facing application preferences.
class AppSettingsController extends ChangeNotifier {
  AppSettingsController({required this.dataDir});

  static const _settingsFileName = 'settings.json';
  static const defaultChatFontScale = 1.0;
  static const minChatFontScale = 0.85;
  static const maxChatFontScale = 1.35;

  final String dataDir;
  ThemeMode _themeMode = ThemeMode.system;
  AppLanguage _language = AppLanguage.system;
  AppAccentColor _accentColor = AppAccentColor.blue;

  /// `null` until the user flips the switch, so the platform default keeps
  /// applying to installs that never chose.
  bool? _followSystemAccentColorChoice;
  Color? _systemAccentColor;
  bool _usePureBackground = false;
  double _chatFontScale = defaultChatFontScale;
  bool _notificationsEnabled = true;
  bool _notifyWhenAppInForeground = true;
  bool _notifyMentionsOnly = false;
  bool _treatMessagesAsMarkdown = false;
  bool _shareOnlineStatus = true;
  bool _showMoreErrorMessages = false;
  PushProviderKind _pushProviderKind = PushProviderKind.platformDefault;
  bool _hasLoaded = false;
  bool _isDisposed = false;

  ThemeMode get themeMode => _themeMode;
  AppLanguage get language => _language;
  AppAccentColor get accentColor => _accentColor;
  bool get followSystemAccentColor =>
      _followSystemAccentColorChoice ?? _followSystemAccentColorByDefault;

  /// Android derives its palette from the wallpaper, so following it is the
  /// native look; desktop accent colors are a less expected theme source.
  static bool get _followSystemAccentColorByDefault =>
      defaultTargetPlatform == TargetPlatform.android;

  /// The OS accent color, or `null` where the platform has none; only then is
  /// the "follow system colors" option hidden.
  Color? get systemAccentColor => _systemAccentColor;

  /// The seed the app theme is built from.
  Color get themeSeedColor =>
      (followSystemAccentColor ? _systemAccentColor : null) ??
      _accentColor.seedColor;
  bool get usePureBackground => _usePureBackground;
  double get chatFontScale => _chatFontScale;
  bool get notificationsEnabled => _notificationsEnabled;
  bool get notifyWhenAppInForeground => _notifyWhenAppInForeground;
  bool get notifyMentionsOnly => _notifyMentionsOnly;
  bool get treatMessagesAsMarkdown => _treatMessagesAsMarkdown;
  bool get shareOnlineStatus => _shareOnlineStatus;
  bool get showMoreErrorMessages => _showMoreErrorMessages;
  PushProviderKind get pushProviderKind => _pushProviderKind;
  bool get hasLoaded => _hasLoaded;

  static double normalizeChatFontScale(double chatFontScale) {
    if (!chatFontScale.isFinite) {
      return defaultChatFontScale;
    }

    final clamped = chatFontScale.clamp(minChatFontScale, maxChatFontScale);
    return (clamped * 100).round() / 100;
  }

  Future<void> load() async {
    try {
      final settingsFile = _settingsFile;
      if (!await settingsFile.exists()) {
        return;
      }

      final content = await settingsFile.readAsString();
      final settingsJson = jsonDecode(content);
      if (settingsJson is Map<String, Object?>) {
        _themeMode = _themeModeFromJson(settingsJson['themeMode']);
        _language = AppLanguage.byId(settingsJson['language']);
        _accentColor = AppAccentColor.byId(
          settingsJson['accentColor'] as String?,
        );
        _followSystemAccentColorChoice =
            settingsJson['followSystemAccentColor'] as bool?;
        _usePureBackground =
            settingsJson['usePureBackground'] as bool? ?? false;
        _chatFontScale = _chatFontScaleFromJson(settingsJson['chatFontScale']);
        _notificationsEnabled =
            settingsJson['notificationsEnabled'] as bool? ?? true;
        _notifyWhenAppInForeground =
            settingsJson['notifyWhenAppInForeground'] as bool? ?? true;
        _notifyMentionsOnly =
            settingsJson['notifyMentionsOnly'] as bool? ?? false;
        _treatMessagesAsMarkdown =
            settingsJson['treatMessagesAsMarkdown'] as bool? ?? false;
        _shareOnlineStatus = settingsJson['shareOnlineStatus'] as bool? ?? true;
        _showMoreErrorMessages =
            settingsJson['showMoreErrorMessages'] as bool? ?? false;
        _pushProviderKind = PushProviderKind.byId(
          settingsJson['pushProviderId'] as String?,
        );
      }
    } catch (_) {
      _themeMode = ThemeMode.system;
      _language = AppLanguage.system;
      _accentColor = AppAccentColor.blue;
      _followSystemAccentColorChoice = null;
      _usePureBackground = false;
      _chatFontScale = defaultChatFontScale;
      _notificationsEnabled = true;
      _notifyWhenAppInForeground = true;
      _notifyMentionsOnly = false;
      _treatMessagesAsMarkdown = false;
      _shareOnlineStatus = true;
      _showMoreErrorMessages = false;
      _pushProviderKind = PushProviderKind.platformDefault;
    } finally {
      _hasLoaded = true;
      _notifySettingsChanged();
    }
  }

  Future<void> setThemeMode(ThemeMode themeMode) async {
    if (_themeMode == themeMode) {
      return;
    }

    final previousThemeMode = _themeMode;
    _themeMode = themeMode;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _themeMode = previousThemeMode;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setLanguage(AppLanguage language) async {
    if (_language == language) {
      return;
    }

    final previousLanguage = _language;
    _language = language;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _language = previousLanguage;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setAccentColor(AppAccentColor accentColor) async {
    if (_accentColor == accentColor) {
      return;
    }

    final previousAccentColor = _accentColor;
    _accentColor = accentColor;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _accentColor = previousAccentColor;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setFollowSystemAccentColor(bool followSystemAccentColor) async {
    if (this.followSystemAccentColor == followSystemAccentColor) {
      return;
    }

    final previousChoice = _followSystemAccentColorChoice;
    _followSystemAccentColorChoice = followSystemAccentColor;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _followSystemAccentColorChoice = previousChoice;
      _notifySettingsChanged();
      rethrow;
    }
  }

  /// Re-reads the OS accent color, which changes with the wallpaper or the
  /// desktop's appearance settings while the app keeps running.
  Future<void> refreshSystemAccentColor() async {
    if (!SystemAccentColor.isSupported) {
      return;
    }
    final systemAccentColor = await SystemAccentColor.load();
    if (_systemAccentColor == systemAccentColor) {
      return;
    }

    _systemAccentColor = systemAccentColor;
    _notifySettingsChanged();
  }

  Future<void> setUsePureBackground(bool usePureBackground) async {
    if (_usePureBackground == usePureBackground) {
      return;
    }

    final previousUsePureBackground = _usePureBackground;
    _usePureBackground = usePureBackground;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _usePureBackground = previousUsePureBackground;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setChatFontScale(double chatFontScale) async {
    final normalizedChatFontScale = normalizeChatFontScale(chatFontScale);
    if ((_chatFontScale - normalizedChatFontScale).abs() < 0.005) {
      return;
    }

    final previousChatFontScale = _chatFontScale;
    _chatFontScale = normalizedChatFontScale;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _chatFontScale = previousChatFontScale;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setNotificationsEnabled(bool notificationsEnabled) async {
    if (_notificationsEnabled == notificationsEnabled) {
      return;
    }

    final previousNotificationsEnabled = _notificationsEnabled;
    _notificationsEnabled = notificationsEnabled;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _notificationsEnabled = previousNotificationsEnabled;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setNotifyWhenAppInForeground(
    bool notifyWhenAppInForeground,
  ) async {
    if (_notifyWhenAppInForeground == notifyWhenAppInForeground) {
      return;
    }

    final previousNotifyWhenAppInForeground = _notifyWhenAppInForeground;
    _notifyWhenAppInForeground = notifyWhenAppInForeground;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _notifyWhenAppInForeground = previousNotifyWhenAppInForeground;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setNotifyMentionsOnly(bool notifyMentionsOnly) async {
    if (_notifyMentionsOnly == notifyMentionsOnly) {
      return;
    }

    final previousNotifyMentionsOnly = _notifyMentionsOnly;
    _notifyMentionsOnly = notifyMentionsOnly;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _notifyMentionsOnly = previousNotifyMentionsOnly;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setTreatMessagesAsMarkdown(bool treatMessagesAsMarkdown) async {
    if (_treatMessagesAsMarkdown == treatMessagesAsMarkdown) {
      return;
    }

    final previousTreatMessagesAsMarkdown = _treatMessagesAsMarkdown;
    _treatMessagesAsMarkdown = treatMessagesAsMarkdown;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _treatMessagesAsMarkdown = previousTreatMessagesAsMarkdown;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setShareOnlineStatus(bool shareOnlineStatus) async {
    if (_shareOnlineStatus == shareOnlineStatus) {
      return;
    }

    final previousShareOnlineStatus = _shareOnlineStatus;
    _shareOnlineStatus = shareOnlineStatus;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _shareOnlineStatus = previousShareOnlineStatus;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setShowMoreErrorMessages(bool showMoreErrorMessages) async {
    if (_showMoreErrorMessages == showMoreErrorMessages) {
      return;
    }

    final previousShowMoreErrorMessages = _showMoreErrorMessages;
    _showMoreErrorMessages = showMoreErrorMessages;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _showMoreErrorMessages = previousShowMoreErrorMessages;
      _notifySettingsChanged();
      rethrow;
    }
  }

  Future<void> setPushProviderKind(PushProviderKind pushProviderKind) async {
    if (_pushProviderKind == pushProviderKind) {
      return;
    }

    final previousPushProviderKind = _pushProviderKind;
    _pushProviderKind = pushProviderKind;
    _notifySettingsChanged();

    try {
      await _save();
    } catch (_) {
      _pushProviderKind = previousPushProviderKind;
      _notifySettingsChanged();
      rethrow;
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }

  File get _settingsFile =>
      File('$dataDir${Platform.pathSeparator}$_settingsFileName');

  static ThemeMode _themeModeFromJson(Object? value) {
    for (final themeMode in ThemeMode.values) {
      if (themeMode.name == value) {
        return themeMode;
      }
    }
    return ThemeMode.system;
  }

  static double _chatFontScaleFromJson(Object? value) {
    if (value is num) {
      return normalizeChatFontScale(value.toDouble());
    }
    return defaultChatFontScale;
  }

  Future<void> _save() async {
    await Directory(dataDir).create(recursive: true);
    await _settingsFile.writeAsString(
      jsonEncode(<String, Object?>{
        'themeMode': _themeMode.name,
        'language': _language.id,
        'accentColor': _accentColor.id,
        'followSystemAccentColor': ?_followSystemAccentColorChoice,
        'usePureBackground': _usePureBackground,
        'chatFontScale': _chatFontScale,
        'notificationsEnabled': _notificationsEnabled,
        'notifyWhenAppInForeground': _notifyWhenAppInForeground,
        'notifyMentionsOnly': _notifyMentionsOnly,
        'treatMessagesAsMarkdown': _treatMessagesAsMarkdown,
        'shareOnlineStatus': _shareOnlineStatus,
        'showMoreErrorMessages': _showMoreErrorMessages,
        'pushProviderId': _pushProviderKind.id,
      }),
    );
  }

  void _notifySettingsChanged() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }
}

/// Makes the application settings controller available below the app root.
class AppSettingsScope extends InheritedNotifier<AppSettingsController> {
  const AppSettingsScope({
    required AppSettingsController controller,
    required super.child,
    super.key,
  }) : super(notifier: controller);

  static AppSettingsController of(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<AppSettingsScope>();
    assert(scope != null, 'AppSettingsScope was not found in the widget tree.');
    return scope!.notifier!;
  }

  /// Like [of], but returns `null` above the app root (e.g. in widget tests).
  static AppSettingsController? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<AppSettingsScope>()
        ?.notifier;
  }

  /// Reads the controller without subscribing [context] to changes, for use
  /// in callbacks outside `build()`. Returns `null` above the app root.
  static AppSettingsController? maybeRead(BuildContext context) {
    return context.getInheritedWidgetOfExactType<AppSettingsScope>()?.notifier;
  }
}
