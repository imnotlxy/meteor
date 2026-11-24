import 'dart:async';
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
}

/// How fast voice and audio messages play.
enum VoicePlaybackSpeed {
  normal('1', 1.0),
  fast('1.5', 1.5),
  faster('2', 2.0);

  const VoicePlaybackSpeed(this.id, this.rate);

  /// The value persisted in the settings file.
  final String id;
  final double rate;

  /// Shown as is in every language, e.g. "1.5×".
  String get label => '$id×';

  /// The speed a tap on the speed button switches to.
  VoicePlaybackSpeed get next => values[(index + 1) % values.length];
}

/// How one setting is stored in the settings file.
///
/// Each entry decodes on its own: a missing or malformed value falls back to
/// [defaultValue] without touching the other settings.
@visibleForTesting
class AppSetting<T> {
  AppSetting(
    this.key, {
    required this.defaultValue,
    required this._decode,
    required this._encode,
  });

  AppSetting.flag(String key, {required T defaultValue})
    : this(
        key,
        defaultValue: defaultValue,
        decode: (json) => json is T ? json as T : null,
        encode: (value) => value,
      );

  /// A choice among [values], stored as its [idOf].
  AppSetting.choice(
    String key, {
    required T defaultValue,
    required List<T> values,
    required String Function(T value) idOf,
  }) : this(
         key,
         defaultValue: defaultValue,
         decode: (json) =>
             values.where((value) => idOf(value) == json).firstOrNull,
         encode: idOf,
       );

  final String key;
  final T defaultValue;

  /// Returns `null` for a value this setting cannot take.
  final T? Function(Object json) _decode;

  /// Returns `null` to leave the key out of the file.
  final Object? Function(T value) _encode;

  T decode(Object? json) =>
      (json == null ? null : _decode(json)) ?? defaultValue;

  Object? encode(Object? value) => _encode(value as T);
}

/// Loads, exposes, and persists user-facing application preferences.
class AppSettingsController extends ChangeNotifier {
  AppSettingsController({required this.dataDir});

  static const _settingsFileName = 'settings.json';
  static const _customEmojiKey = 'customEmoji';
  static const defaultChatFontScale = 1.0;
  static const minChatFontScale = 0.85;
  static const maxChatFontScale = 1.35;

  static final _themeMode = AppSetting<ThemeMode>.choice(
    'themeMode',
    defaultValue: ThemeMode.system,
    values: ThemeMode.values,
    idOf: (themeMode) => themeMode.name,
  );
  static final _language = AppSetting<AppLanguage>.choice(
    'language',
    defaultValue: AppLanguage.system,
    values: AppLanguage.values,
    idOf: (language) => language.id,
  );
  static final _accentColor = AppSetting<AppAccentColor>.choice(
    'accentColor',
    defaultValue: AppAccentColor.blue,
    values: AppAccentColor.values,
    idOf: (accentColor) => accentColor.id,
  );

  /// `null` until the user flips the switch, so the platform default keeps
  /// applying to installs that never chose.
  static final _followSystemAccentColor = AppSetting<bool?>.flag(
    'followSystemAccentColor',
    defaultValue: null,
  );
  static final _usePureBackground = AppSetting<bool>.flag(
    'usePureBackground',
    defaultValue: false,
  );
  static final _chatFontScale = AppSetting<double>(
    'chatFontScale',
    defaultValue: defaultChatFontScale,
    decode: (json) =>
        json is num ? normalizeChatFontScale(json.toDouble()) : null,
    encode: (chatFontScale) => chatFontScale,
  );
  static final _notificationsEnabled = AppSetting<bool>.flag(
    'notificationsEnabled',
    defaultValue: true,
  );
  static final _notifyWhenAppInForeground = AppSetting<bool>.flag(
    'notifyWhenAppInForeground',
    defaultValue: true,
  );
  static final _notifyMentionsOnly = AppSetting<bool>.flag(
    'notifyMentionsOnly',
    defaultValue: false,
  );
  static final _playChatSounds = AppSetting<bool>.flag(
    'playChatSounds',
    defaultValue: true,
  );
  static final _treatMessagesAsMarkdown = AppSetting<bool>.flag(
    'treatMessagesAsMarkdown',
    defaultValue: false,
  );
  static final _sendMessageShortcut = AppSetting<SendMessageShortcut>.choice(
    'sendMessageShortcut',
    defaultValue: SendMessageShortcut.enter,
    values: SendMessageShortcut.values,
    idOf: (shortcut) => shortcut.id,
  );
  static final _showDeletedMessages = AppSetting<bool>.flag(
    'showDeletedMessages',
    defaultValue: true,
  );
  static final _animateMessageDeletion = AppSetting<bool>.flag(
    'animateMessageDeletion',
    defaultValue: true,
  );
  static final _autoplayAnimations = AppSetting<bool>.flag(
    'autoplayAnimations',
    defaultValue: true,
  );
  static final _useServerMessageSearch = AppSetting<bool>.flag(
    'useServerMessageSearch',
    defaultValue: true,
  );
  static final _hideUnknownEvents = AppSetting<bool>.flag(
    'hideUnknownEvents',
    defaultValue: false,
  );
  static final _playVoiceMessagesInSequence = AppSetting<bool>.flag(
    'playVoiceMessagesInSequence',
    defaultValue: true,
  );
  static final _keepVoicePlayingOutsideRoom = AppSetting<bool>.flag(
    'keepVoicePlayingOutsideRoom',
    defaultValue: true,
  );
  static final _voicePlaybackSpeed = AppSetting<VoicePlaybackSpeed>.choice(
    'voicePlaybackSpeed',
    defaultValue: VoicePlaybackSpeed.normal,
    values: VoicePlaybackSpeed.values,
    idOf: (speed) => speed.id,
  );
  static final _emojiSkinTone = AppSetting<EmojiSkinTone>.choice(
    'emojiSkinTone',
    defaultValue: EmojiSkinTone.none,
    values: EmojiSkinTone.values,
    idOf: (tone) => tone.id,
  );
  static final _doubleTapReactionEnabled = AppSetting<bool>.flag(
    'doubleTapReactionEnabled',
    defaultValue: true,
  );

  /// `null` for the thumbs up, which follows the skin tone setting.
  static final _doubleTapReactionEmoji = AppSetting<String?>.flag(
    'doubleTapReactionEmoji',
    defaultValue: null,
  );
  static final _shareOnlineStatus = AppSetting<bool>.flag(
    'shareOnlineStatus',
    defaultValue: true,
  );
  static final _sendReadReceipts = AppSetting<bool>.flag(
    'sendReadReceipts',
    defaultValue: true,
  );
  static final _sendTypingNotifications = AppSetting<bool>.flag(
    'sendTypingNotifications',
    defaultValue: true,
  );

  /// Off in encrypted rooms by default: the homeserver reads the page, so
  /// asking it gives away a link of a message it cannot read itself.
  static final _linkPreviewsInEncryptedRooms = AppSetting<bool>.flag(
    'linkPreviewsInEncryptedRooms',
    defaultValue: false,
  );
  static final _linkPreviewsInUnencryptedRooms = AppSetting<bool>.flag(
    'linkPreviewsInUnencryptedRooms',
    defaultValue: true,
  );
  static final _showMoreErrorMessages = AppSetting<bool>.flag(
    'showMoreErrorMessages',
    defaultValue: false,
  );
  static final _developerOptionsEnabled = AppSetting<bool>.flag(
    'developerOptionsEnabled',
    defaultValue: false,
  );
  static final _callsEnabled = AppSetting<bool>.flag(
    'callsEnabled',
    defaultValue: false,
  );

  /// `null` until the user picks one, so the default follows what this
  /// platform supports instead of being fixed by the first save.
  static final _pushProviderKind = AppSetting<PushProviderKind?>(
    'pushProviderId',
    defaultValue: null,
    decode: (json) => PushProviderKind.supportedOnThisPlatform
        .where((kind) => kind.id == json)
        .firstOrNull,
    encode: (kind) => kind?.id,
  );

  /// The server the login page was last used with, as the user typed it.
  static final _lastLoginServer = AppSetting<String?>.flag(
    'lastLoginServer',
    defaultValue: null,
  );

  static final List<AppSetting<Object?>> _settings = [
    _themeMode,
    _language,
    _accentColor,
    _followSystemAccentColor,
    _usePureBackground,
    _chatFontScale,
    _notificationsEnabled,
    _notifyWhenAppInForeground,
    _notifyMentionsOnly,
    _playChatSounds,
    _treatMessagesAsMarkdown,
    _sendMessageShortcut,
    _showDeletedMessages,
    _animateMessageDeletion,
    _autoplayAnimations,
    _useServerMessageSearch,
    _hideUnknownEvents,
    _playVoiceMessagesInSequence,
    _keepVoicePlayingOutsideRoom,
    _voicePlaybackSpeed,
    _emojiSkinTone,
    _doubleTapReactionEnabled,
    _doubleTapReactionEmoji,
    _shareOnlineStatus,
    _sendReadReceipts,
    _sendTypingNotifications,
    _linkPreviewsInEncryptedRooms,
    _linkPreviewsInUnencryptedRooms,
    _showMoreErrorMessages,
    _developerOptionsEnabled,
    _callsEnabled,
    _pushProviderKind,
    _lastLoginServer,
  ];

  @visibleForTesting
  static List<AppSetting<Object?>> get descriptors => _settings;

  final String dataDir;

  /// The user's own emoji. They belong to this device rather than to an
  /// account, and change without [notifyListeners], so editing them does not
  /// rebuild everything that depends on the theme and language.
  late final customEmoji = CustomEmojiController(
    // Like other settings, a failed write keeps the change in memory for the
    // next write to retry.
    onChanged: () => (_queuedSave ??= _save()).ignore(),
  );
  final _values = <AppSetting<Object?>, Object?>{};

  /// Keys this build does not know, such as ones a newer build wrote, are
  /// written back untouched so running an older build does not erase them.
  Map<String, Object?> _unknownEntries = const {};
  Color? _systemAccentColor;
  bool _hasLoaded = false;
  bool _isDisposed = false;
  bool _hasUnsavedChanges = false;
  Future<void> _lastSave = Future.value();
  Future<void>? _queuedSave;

  /// Whether the last write of the settings failed, which leaves the values
  /// here only in memory. Every write holds all settings, so the next one that
  /// works ends this.
  bool get hasUnsavedChanges => _hasUnsavedChanges;

  /// Writes the settings again after a failed write.
  Future<void> saveAgain() => _queuedSave ??= _save();

  ThemeMode get themeMode => _get(_themeMode);
  AppLanguage get language => _get(_language);
  AppAccentColor get accentColor => _get(_accentColor);
  bool get followSystemAccentColor =>
      _get(_followSystemAccentColor) ?? _followSystemAccentColorByDefault;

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
      accentColor.seedColor;
  bool get usePureBackground => _get(_usePureBackground);
  double get chatFontScale => _get(_chatFontScale);
  bool get notificationsEnabled => _get(_notificationsEnabled);
  bool get notifyWhenAppInForeground => _get(_notifyWhenAppInForeground);
  bool get notifyMentionsOnly => _get(_notifyMentionsOnly);

  /// Whether the open chat sounds as messages are sent and arrive, see
  /// `ChatSounds`.
  bool get playChatSounds => _get(_playChatSounds);
  bool get treatMessagesAsMarkdown => _get(_treatMessagesAsMarkdown);
  SendMessageShortcut get sendMessageShortcut => _get(_sendMessageShortcut);
  bool get showDeletedMessages => _get(_showDeletedMessages);

  /// Whether a deleted message crumbles away and its row resizes smoothly,
  /// instead of being replaced at once.
  bool get animateMessageDeletion => _get(_animateMessageDeletion);

  /// Whether GIFs, animated images and short silent videos play and loop in
  /// the timeline on their own, rather than wait on their first frame for a
  /// tap. The system's reduce-motion setting holds them still either way.
  bool get autoplayAnimations => _get(_autoplayAnimations);

  /// Whether message search in unencrypted rooms asks the homeserver, which
  /// covers all history, instead of looking through the history loaded on
  /// this device. Some servers cannot find words in CJK text.
  bool get useServerMessageSearch => _get(_useServerMessageSearch);

  /// Whether messages of a type Meteor does not know are left out rather than
  /// shown by their text. Rust reads the saved value too, for notifications resolved without the app running.
  bool get hideUnknownEvents => _get(_hideUnknownEvents);

  /// Whether a voice message that ends goes on to the next one in the same
  /// chat that the user has not listened to yet.
  bool get playVoiceMessagesInSequence => _get(_playVoiceMessagesInSequence);

  /// Whether a voice message keeps playing after its chat is closed, with a
  /// player bar on top to control it.
  bool get keepVoicePlayingOutsideRoom => _get(_keepVoicePlayingOutsideRoom);

  VoicePlaybackSpeed get voicePlaybackSpeed => _get(_voicePlaybackSpeed);
  EmojiSkinTone get emojiSkinTone => _get(_emojiSkinTone);

  bool get doubleTapReactionEnabled => _get(_doubleTapReactionEnabled);

  /// What double-tapping a message reacts with, whether or not it is
  /// enabled: the user's choice, or a thumbs up in their skin tone.
  String get doubleTapReactionEmoji =>
      _get(_doubleTapReactionEmoji) ?? _defaultDoubleTapReaction;

  String get _defaultDoubleTapReaction =>
      EmojiCatalog.entry('👍')?.withSkinTone(emojiSkinTone) ?? '👍';
  bool get shareOnlineStatus => _get(_shareOnlineStatus);

  /// Whether reading a room sends a public read receipt rather than a
  /// private one only the user's own devices see.
  bool get sendReadReceipts => _get(_sendReadReceipts);
  bool get sendTypingNotifications => _get(_sendTypingNotifications);
  bool get showMoreErrorMessages => _get(_showMoreErrorMessages);

  /// Whether messages show previews of the pages they link to, which the
  /// homeserver reads, in rooms with or without encryption.
  bool linkPreviewsIn({required bool encrypted}) => encrypted
      ? _get(_linkPreviewsInEncryptedRooms)
      : _get(_linkPreviewsInUnencryptedRooms);

  /// Whether settings show the developer options and messages offer "View
  /// source". Stays on this device.
  bool get developerOptionsEnabled => _get(_developerOptionsEnabled);

  /// Whether the experimental voice and video calls are on: the ways into a
  /// call, and calls ringing. A call this device is in goes on when they are
  /// turned off.
  bool get callsEnabled => _get(_callsEnabled);
  PushProviderKind get pushProviderKind =>
      _get(_pushProviderKind) ?? PushProviderKind.platformDefault;

  /// The server the login page was last used with, as the user typed it.
  String? get lastLoginServer => _get(_lastLoginServer);
  bool get hasLoaded => _hasLoaded;

  /// The stored value of [setting], before platform defaults are applied.
  @visibleForTesting
  Object? valueOf(AppSetting<Object?> setting) => _get(setting);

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
      if (await _readSettingsFile() case final settingsJson?) {
        _restore(settingsJson);
      }
    } finally {
      _hasLoaded = true;
      _notifySettingsChanged();
    }
  }

  /// `null` when there is no settings file yet. A file that cannot be read
  /// or is not a JSON object yields no entries, so every setting falls back
  /// to its default.
  Future<Map<String, Object?>?> _readSettingsFile() async {
    final settingsFile = _settingsFile;
    try {
      if (!await settingsFile.exists()) {
        return null;
      }
      final settingsJson = jsonDecode(await settingsFile.readAsString());
      return settingsJson is Map<String, Object?> ? settingsJson : const {};
    } on FileSystemException {
      return const {};
    } on FormatException {
      return const {};
    }
  }

  void _restore(Map<String, Object?> settingsJson) {
    for (final setting in _settings) {
      _values[setting] = setting.decode(settingsJson[setting.key]);
    }
    _migrateShowMoreErrorMessages(settingsJson);
    customEmoji.restore([
      if (settingsJson[_customEmojiKey] case final List<Object?> items)
        for (final item in items) ?CustomEmoji.fromJson(item),
    ]);
    final knownKeys = {
      _customEmojiKey,
      ..._retiredKeys,
      for (final s in _settings) s.key,
    };
    _unknownEntries = {
      for (final MapEntry(:key, :value) in settingsJson.entries)
        if (!knownKeys.contains(key) && _isEncodable(value)) key: value,
    };
  }

  /// Pre-release migration, to be removed before the official release: keys
  /// of settings that are gone, dropped rather than kept as unknown. Apple's
  /// servers are no longer offered for transcription.
  static const _retiredKeys = {'allowAppleSpeechServers'};

  /// Pre-release migration, to be removed before the official release: "Show
  /// more error messages" moved into the developer options, which have to be
  /// on for it to be switched off again.
  void _migrateShowMoreErrorMessages(Map<String, Object?> settingsJson) {
    if (!settingsJson.containsKey(_developerOptionsEnabled.key) &&
        _get(_showMoreErrorMessages)) {
      _values[_developerOptionsEnabled] = true;
    }
  }

  /// JSON numbers too large for a double decode to infinity, which
  /// `jsonEncode` rejects; keeping one would block every later save.
  static bool _isEncodable(Object? value) {
    try {
      jsonEncode(value);
      return true;
    } on JsonUnsupportedObjectError {
      return false;
    }
  }

  Future<void> setThemeMode(ThemeMode themeMode) => _set(_themeMode, themeMode);

  Future<void> setLanguage(AppLanguage language) => _set(_language, language);

  Future<void> setAccentColor(AppAccentColor accentColor) =>
      _set(_accentColor, accentColor);

  Future<void> setFollowSystemAccentColor(bool followSystemAccentColor) async {
    if (this.followSystemAccentColor == followSystemAccentColor) {
      return;
    }
    return _set(_followSystemAccentColor, followSystemAccentColor);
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

  Future<void> setUsePureBackground(bool usePureBackground) =>
      _set(_usePureBackground, usePureBackground);

  Future<void> setChatFontScale(double chatFontScale) async {
    final normalizedChatFontScale = normalizeChatFontScale(chatFontScale);
    if ((this.chatFontScale - normalizedChatFontScale).abs() < 0.005) {
      return;
    }
    return _set(_chatFontScale, normalizedChatFontScale);
  }

  Future<void> setNotificationsEnabled(bool notificationsEnabled) =>
      _set(_notificationsEnabled, notificationsEnabled);

  Future<void> setNotifyWhenAppInForeground(bool notifyWhenAppInForeground) =>
      _set(_notifyWhenAppInForeground, notifyWhenAppInForeground);

  Future<void> setNotifyMentionsOnly(bool notifyMentionsOnly) =>
      _set(_notifyMentionsOnly, notifyMentionsOnly);

  Future<void> setPlayChatSounds(bool playChatSounds) =>
      _set(_playChatSounds, playChatSounds);

  Future<void> setTreatMessagesAsMarkdown(bool treatMessagesAsMarkdown) =>
      _set(_treatMessagesAsMarkdown, treatMessagesAsMarkdown);

  Future<void> setSendMessageShortcut(
    SendMessageShortcut sendMessageShortcut,
  ) => _set(_sendMessageShortcut, sendMessageShortcut);

  Future<void> setShowDeletedMessages(bool showDeletedMessages) =>
      _set(_showDeletedMessages, showDeletedMessages);

  Future<void> setAnimateMessageDeletion(bool animateMessageDeletion) =>
      _set(_animateMessageDeletion, animateMessageDeletion);

  Future<void> setAutoplayAnimations(bool autoplayAnimations) =>
      _set(_autoplayAnimations, autoplayAnimations);

  Future<void> setUseServerMessageSearch(bool useServerMessageSearch) =>
      _set(_useServerMessageSearch, useServerMessageSearch);

  Future<void> setHideUnknownEvents(bool hideUnknownEvents) =>
      _set(_hideUnknownEvents, hideUnknownEvents);

  Future<void> setPlayVoiceMessagesInSequence(bool playInSequence) =>
      _set(_playVoiceMessagesInSequence, playInSequence);

  Future<void> setKeepVoicePlayingOutsideRoom(bool keepPlaying) =>
      _set(_keepVoicePlayingOutsideRoom, keepPlaying);

  Future<void> setVoicePlaybackSpeed(VoicePlaybackSpeed speed) =>
      _set(_voicePlaybackSpeed, speed);

  Future<void> setEmojiSkinTone(EmojiSkinTone emojiSkinTone) =>
      _set(_emojiSkinTone, emojiSkinTone);

  Future<void> setDoubleTapReactionEnabled(bool enabled) =>
      _set(_doubleTapReactionEnabled, enabled);

  /// Picking the thumbs up again goes back to following the skin tone.
  Future<void> setDoubleTapReactionEmoji(String emoji) => _set(
    _doubleTapReactionEmoji,
    emoji == _defaultDoubleTapReaction ? null : emoji,
  );

  Future<void> setShareOnlineStatus(bool shareOnlineStatus) =>
      _set(_shareOnlineStatus, shareOnlineStatus);

  Future<void> setSendReadReceipts(bool sendReadReceipts) =>
      _set(_sendReadReceipts, sendReadReceipts);

  Future<void> setSendTypingNotifications(bool sendTypingNotifications) =>
      _set(_sendTypingNotifications, sendTypingNotifications);

  Future<void> setLinkPreviewsIn(bool enabled, {required bool encrypted}) =>
      _set(
        encrypted
            ? _linkPreviewsInEncryptedRooms
            : _linkPreviewsInUnencryptedRooms,
        enabled,
      );

  Future<void> setShowMoreErrorMessages(bool showMoreErrorMessages) =>
      _set(_showMoreErrorMessages, showMoreErrorMessages);

  /// Turning them off also turns off what they hold, which could otherwise
  /// no longer be switched back.
  Future<void> setDeveloperOptionsEnabled(bool enabled) async {
    if (!enabled) {
      unawaited(_set(_showMoreErrorMessages, false));
    }
    return _set(_developerOptionsEnabled, enabled);
  }

  Future<void> setCallsEnabled(bool enabled) => _set(_callsEnabled, enabled);

  Future<void> setPushProviderKind(PushProviderKind pushProviderKind) async {
    if (this.pushProviderKind == pushProviderKind) {
      return;
    }
    return _set(_pushProviderKind, pushProviderKind);
  }

  /// Saved without [notifyListeners]: only the next login page reads it, so
  /// nothing on screen needs to rebuild.
  Future<void> setLastLoginServer(String server) =>
      _set(_lastLoginServer, server, notify: false);

  @override
  void dispose() {
    _isDisposed = true;
    customEmoji.dispose();
    super.dispose();
  }

  File get _settingsFile =>
      File('$dataDir${Platform.pathSeparator}$_settingsFileName');

  T _get<T>(AppSetting<T> setting) => _values.containsKey(setting)
      ? _values[setting] as T
      : setting.defaultValue;

  /// Shows a changed setting at once and persists it. The choice stays in
  /// memory even if writing fails: there is nothing the user could do about
  /// a full or read-only disk, and the next change writes it again.
  Future<void> _set<T>(AppSetting<T> setting, T value, {bool notify = true}) {
    if (_get(setting) == value) {
      return Future.value();
    }

    _values[setting] = value;
    if (notify) {
      _notifySettingsChanged();
    }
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
    unawaited(
      save.then(
        (_) => _setHasUnsavedChanges(false),
        onError: (_) => _setHasUnsavedChanges(true),
      ),
    );
    return save;
  }

  void _setHasUnsavedChanges(bool value) {
    if (_hasUnsavedChanges != value) {
      _hasUnsavedChanges = value;
      _notifySettingsChanged();
    }
  }

  String _encode() {
    return jsonEncode(<String, Object?>{
      ..._unknownEntries,
      for (final setting in _settings)
        setting.key: ?setting.encode(_get(setting)),
      _customEmojiKey: customEmoji.toJson(),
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
