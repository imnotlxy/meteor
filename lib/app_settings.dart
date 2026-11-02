import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/services/atomic_file.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/system_accent_color.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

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

  /// The user's own emoji. They belong to this device rather than to an
  /// account, and change without [notifyListeners], so editing them does not
  /// rebuild everything that depends on the theme and language.
  late final customEmoji = CustomEmojiController(
    // Like other settings, a failed write keeps the change in memory for the
    // next write to retry.
    onChanged: () => (_queuedSave ??= _save()).ignore(),
  );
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
  SendMessageShortcut _sendMessageShortcut = SendMessageShortcut.enter;
  bool _showDeletedMessages = true;
  bool _animateMessageDeletion = true;
  EmojiSkinTone _emojiSkinTone = EmojiSkinTone.none;
  bool _shareOnlineStatus = true;
  bool _showMoreErrorMessages = false;
  PushProviderKind _pushProviderKind = PushProviderKind.platformDefault;
  String? _lastLoginServer;
  bool _hasLoaded = false;
  bool _isDisposed = false;
  Future<void> _lastSave = Future.value();
  Future<void>? _queuedSave;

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
  SendMessageShortcut get sendMessageShortcut => _sendMessageShortcut;
  bool get showDeletedMessages => _showDeletedMessages;

  /// Whether a deleted message crumbles away and its row resizes smoothly,
  /// instead of being replaced at once.
  bool get animateMessageDeletion => _animateMessageDeletion;
  EmojiSkinTone get emojiSkinTone => _emojiSkinTone;
  bool get shareOnlineStatus => _shareOnlineStatus;
  bool get showMoreErrorMessages => _showMoreErrorMessages;
  PushProviderKind get pushProviderKind => _pushProviderKind;

  /// The server the login page was last used with, as the user typed it.
  String? get lastLoginServer => _lastLoginServer;
  bool get hasLoaded => _hasLoaded;

  /// Completes once every change made so far has been written.
  @visibleForTesting
  Future<void> get pendingSave => _lastSave;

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
        _sendMessageShortcut = SendMessageShortcut.byId(
          settingsJson['sendMessageShortcut'],
        );
        _showDeletedMessages =
            settingsJson['showDeletedMessages'] as bool? ?? true;
        _animateMessageDeletion =
            settingsJson['animateMessageDeletion'] as bool? ?? true;
        _emojiSkinTone = EmojiSkinTone.byId(settingsJson['emojiSkinTone']);
        _shareOnlineStatus = settingsJson['shareOnlineStatus'] as bool? ?? true;
        _showMoreErrorMessages =
            settingsJson['showMoreErrorMessages'] as bool? ?? false;
        _pushProviderKind = PushProviderKind.byId(
          settingsJson['pushProviderId'] as String?,
        );
        _lastLoginServer = settingsJson['lastLoginServer'] as String?;
        customEmoji.restore([
          if (settingsJson['customEmoji'] case final List<Object?> items)
            for (final item in items) ?CustomEmoji.fromJson(item),
        ]);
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
      _sendMessageShortcut = SendMessageShortcut.enter;
      _showDeletedMessages = true;
      _animateMessageDeletion = true;
      _emojiSkinTone = EmojiSkinTone.none;
      _shareOnlineStatus = true;
      _showMoreErrorMessages = false;
      _pushProviderKind = PushProviderKind.platformDefault;
      _lastLoginServer = null;
      customEmoji.restore(const []);
    } finally {
      _hasLoaded = true;
      _notifySettingsChanged();
    }
  }

  Future<void> setThemeMode(ThemeMode themeMode) async {
    if (_themeMode == themeMode) {
      return;
    }

    _themeMode = themeMode;
    return _changed();
  }

  Future<void> setLanguage(AppLanguage language) async {
    if (_language == language) {
      return;
    }

    _language = language;
    return _changed();
  }

  Future<void> setAccentColor(AppAccentColor accentColor) async {
    if (_accentColor == accentColor) {
      return;
    }

    _accentColor = accentColor;
    return _changed();
  }

  Future<void> setFollowSystemAccentColor(bool followSystemAccentColor) async {
    if (this.followSystemAccentColor == followSystemAccentColor) {
      return;
    }

    _followSystemAccentColorChoice = followSystemAccentColor;
    return _changed();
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

    _usePureBackground = usePureBackground;
    return _changed();
  }

  Future<void> setChatFontScale(double chatFontScale) async {
    final normalizedChatFontScale = normalizeChatFontScale(chatFontScale);
    if ((_chatFontScale - normalizedChatFontScale).abs() < 0.005) {
      return;
    }

    _chatFontScale = normalizedChatFontScale;
    return _changed();
  }

  Future<void> setNotificationsEnabled(bool notificationsEnabled) async {
    if (_notificationsEnabled == notificationsEnabled) {
      return;
    }

    _notificationsEnabled = notificationsEnabled;
    return _changed();
  }

  Future<void> setNotifyWhenAppInForeground(
    bool notifyWhenAppInForeground,
  ) async {
    if (_notifyWhenAppInForeground == notifyWhenAppInForeground) {
      return;
    }

    _notifyWhenAppInForeground = notifyWhenAppInForeground;
    return _changed();
  }

  Future<void> setNotifyMentionsOnly(bool notifyMentionsOnly) async {
    if (_notifyMentionsOnly == notifyMentionsOnly) {
      return;
    }

    _notifyMentionsOnly = notifyMentionsOnly;
    return _changed();
  }

  Future<void> setTreatMessagesAsMarkdown(bool treatMessagesAsMarkdown) async {
    if (_treatMessagesAsMarkdown == treatMessagesAsMarkdown) {
      return;
    }

    _treatMessagesAsMarkdown = treatMessagesAsMarkdown;
    return _changed();
  }

  Future<void> setSendMessageShortcut(
    SendMessageShortcut sendMessageShortcut,
  ) async {
    if (_sendMessageShortcut == sendMessageShortcut) {
      return;
    }

    _sendMessageShortcut = sendMessageShortcut;
    return _changed();
  }

  Future<void> setShowDeletedMessages(bool showDeletedMessages) async {
    if (_showDeletedMessages == showDeletedMessages) {
      return;
    }

    _showDeletedMessages = showDeletedMessages;
    return _changed();
  }

  Future<void> setAnimateMessageDeletion(bool animateMessageDeletion) async {
    if (_animateMessageDeletion == animateMessageDeletion) {
      return;
    }

    _animateMessageDeletion = animateMessageDeletion;
    return _changed();
  }

  Future<void> setEmojiSkinTone(EmojiSkinTone emojiSkinTone) async {
    if (_emojiSkinTone == emojiSkinTone) {
      return;
    }

    _emojiSkinTone = emojiSkinTone;
    return _changed();
  }

  Future<void> setShareOnlineStatus(bool shareOnlineStatus) async {
    if (_shareOnlineStatus == shareOnlineStatus) {
      return;
    }

    _shareOnlineStatus = shareOnlineStatus;
    return _changed();
  }

  Future<void> setShowMoreErrorMessages(bool showMoreErrorMessages) async {
    if (_showMoreErrorMessages == showMoreErrorMessages) {
      return;
    }

    _showMoreErrorMessages = showMoreErrorMessages;
    return _changed();
  }

  Future<void> setPushProviderKind(PushProviderKind pushProviderKind) async {
    if (_pushProviderKind == pushProviderKind) {
      return;
    }

    _pushProviderKind = pushProviderKind;
    return _changed();
  }

  /// Saved without [notifyListeners]: only the next login page reads it, so
  /// nothing on screen needs to rebuild.
  Future<void> setLastLoginServer(String server) {
    if (_lastLoginServer == server) {
      return Future.value();
    }

    _lastLoginServer = server;
    return _queuedSave ??= _save();
  }

  @override
  void dispose() {
    _isDisposed = true;
    customEmoji.dispose();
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

  /// Shows a changed setting at once and persists it. The choice stays in
  /// memory even if writing fails: there is nothing the user could do about
  /// a full or read-only disk, and the next change writes it again.
  Future<void> _changed() {
    _notifySettingsChanged();
    return _queuedSave ??= _save();
  }

  /// Writes run one at a time so an older write can never land after a newer
  /// one, and changes made while a write is waiting share its turn because it
  /// reads the settings only when it starts.
  Future<void> _save() {
    final save = _lastSave.then<void>((_) {}, onError: (_) {}).then((_) {
      _queuedSave = null;
      return writeFileAtomically(_settingsFile, _encode());
    });
    _lastSave = save;
    return save;
  }

  String _encode() {
    return jsonEncode(<String, Object?>{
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
      'sendMessageShortcut': _sendMessageShortcut.id,
      'showDeletedMessages': _showDeletedMessages,
      'animateMessageDeletion': _animateMessageDeletion,
      'emojiSkinTone': _emojiSkinTone.id,
      'shareOnlineStatus': _shareOnlineStatus,
      'showMoreErrorMessages': _showMoreErrorMessages,
      'pushProviderId': _pushProviderKind.id,
      'customEmoji': customEmoji.toJson(),
      'lastLoginServer': ?_lastLoginServer,
    });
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
