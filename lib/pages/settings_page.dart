import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/app_lock_settings_page.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/models/account_profile.dart';
import 'package:meteor/pages/chat_background_page.dart';
import 'package:meteor/pages/account_page.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/pages/devices_page.dart';
import 'package:meteor/pages/double_tap_reaction_setting.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/pages/ignored_users_page.dart';
import 'package:meteor/pages/media_preview_settings_page.dart';
import 'package:meteor/pages/notification_rules_group.dart';
import 'package:meteor/pages/profile_settings_page.dart';
import 'package:meteor/pages/qr_scanner_debug_page.dart';
import 'package:meteor/pages/full_screen_calls_setting.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/linux_window_frame.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/one_at_a_time.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/sign_out.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/shortcuts/shortcuts_help_dialog.dart';
import 'package:meteor/theme/content_colors.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/account_switcher.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:url_launcher/url_launcher.dart';

/// Saves a change made on a settings page. The page shows the change whether
/// or not the write worked; [_UnsavedSettingsNotice] tells when it did not.
Future<void> _saveSetting(Future<void> Function() save) async {
  try {
    await save();
  } on Object {
    return;
  }
}

Future<bool> _openInBrowser(Uri url) =>
    launchUrl(url, mode: LaunchMode.externalApplication);

/// How many taps on "About" turn on the developer options.
@visibleForTesting
const developerOptionsTaps = 7;

/// A full-screen settings page that displays user account information
/// and various application settings.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, this.openInBrowser = _openInBrowser});

  /// Opens a URL outside the app, telling whether a browser took it.
  final Future<bool> Function(Uri url) openInBrowser;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  AccountProfile? _accountInfo;
  bool _hasLoadedAccountInfo = false;
  bool _isLoggingOut = false;
  final _logout = OneAtATime();
  int _aboutTaps = 0;
  late final Future<AccountManagement> _accountManagement =
      _loadAccountManagement();
  AccountManagement? _loadedAccountManagement;

  @override
  void initState() {
    super.initState();
    unawaited(_accountManagement);
    final cachedProfile = AccountInfoStore.instance.profile;
    _accountInfo = cachedProfile;
    _hasLoadedAccountInfo = cachedProfile != null;
    unawaited(_loadAccountInfo());
  }

  /// An account that cannot be asked is taken for one with a password: the
  /// server still turns down what it does not manage itself.
  Future<AccountManagement> _loadAccountManagement() async {
    AccountManagement management;
    try {
      management = await Hub.accountManagement();
    } on HubException {
      management = const AccountManagement(isExternal: false);
    }
    if (mounted) {
      setState(() => _loadedAccountManagement = management);
    }
    return management;
  }

  /// Waits for the answer, so that a tap right after the page opened cannot
  /// reach the password forms of an account that has none.
  Future<void> _openAccount() async {
    final navigator = Navigator.of(context);
    final management = await _accountManagement;
    if (!mounted) return;
    if (!management.isExternal) {
      unawaited(
        navigator.push(MaterialPageRoute(builder: (_) => const AccountPage())),
      );
      return;
    }
    final url = management.url;
    if (url == null) return;
    final launched = await widget.openInBrowser(Uri.parse(url));
    if (!launched && mounted) {
      showErrorSnackBar(
        context,
        context.l10n.devicesOpenAccountManagementFailed,
        kind: ErrorVisibility.essential,
      );
    }
  }

  Future<void> _loadAccountInfo() async {
    if (!_hasLoadedAccountInfo) {
      final cachedProfile = await AccountInfoStore.instance.loadCached();
      if (!mounted) {
        return;
      }
      if (cachedProfile != null) {
        setState(() {
          _hasLoadedAccountInfo = true;
          _accountInfo = cachedProfile;
        });
      }
    }

    final AccountProfile? profile;
    try {
      profile = await AccountInfoStore.instance.fetch();
    } on HubException {
      return;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _hasLoadedAccountInfo = true;
      _accountInfo = profile;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.settingsTitle)),
      bottomNavigationBar: const _UnsavedSettingsNotice(),
      body: SettingsListView(
        children: [
          _AccountHeader(
            accountInfo: _accountInfo,
            isLoading: !_hasLoadedAccountInfo,
          ),
          ..._buildSettingsGroups(context),
          SettingsGroup(
            children: [
              _LogoutButton(
                isLoading: _isLoggingOut,
                onLogout: () => unawaited(_logout.run(_performLogout)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _buildSettingsGroups(BuildContext context) {
    final l10n = context.l10n;
    final management = _loadedAccountManagement;
    final isExternal = management?.isExternal ?? false;
    return [
      SettingsGroup(
        title: l10n.settingsAccountGroup,
        children: [
          _SettingsTile(
            icon: Icons.person_outline,
            title: l10n.settingsProfile,
            onTap: () => _openProfileSettings(context),
          ),
          if (!isExternal || management?.url != null)
            _SettingsTile(
              icon: Icons.manage_accounts_outlined,
              title: isExternal
                  ? l10n.settingsManageAccount
                  : l10n.settingsAccount,
              trailingIcon: isExternal
                  ? Icons.open_in_new
                  : Icons.chevron_right,
              onTap: () => unawaited(_openAccount()),
            ),
          _SettingsTile(
            icon: Icons.switch_account_outlined,
            title: l10n.accountsSwitch,
            onTap: () => showAccountSwitcher(context, showManageAccount: false),
          ),
          _SettingsTile(
            icon: Icons.devices_outlined,
            title: l10n.settingsDevices,
            onTap: () {
              Navigator.of(context)
                  .push(MaterialPageRoute(builder: (_) => const DevicesPage()));
            },
          ),
          _SettingsTile(
            icon: Icons.lock_outline,
            title: l10n.settingsEncryption,
            onTap: () {
              Navigator.of(
                context,
              ).push(MaterialPageRoute(builder: (_) => const EncryptionPage()));
            },
          ),
          _SettingsTile(
            icon: Icons.wallpaper_outlined,
            title: l10n.chatBackgroundTitle,
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const ChatBackgroundPage()),
              );
            },
          ),
          _SettingsTile(
            icon: Icons.image_outlined,
            title: l10n.mediaPreviewSettingsTitle,
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const MediaPreviewSettingsPage(),
                ),
              );
            },
          ),
          _SettingsTile(
            icon: Icons.block_outlined,
            title: l10n.settingsIgnoredUsers,
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const IgnoredUsersPage()),
              );
            },
          ),
        ],
      ),
      SettingsGroup(
        title: l10n.settingsAppGroup,
        children: [
          _SettingsTile(
            icon: Icons.settings_outlined,
            title: l10n.settingsGeneral,
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const _GeneralSettingsPage()),
              );
            },
          ),
          _SettingsTile(
            icon: Icons.notifications_outlined,
            title: l10n.settingsNotifications,
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const _NotificationSettingsPage(),
                ),
              );
            },
          ),
          _SettingsTile(
            icon: Icons.phonelink_lock_outlined,
            title: l10n.appLockTitle,
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const AppLockSettingsPage()),
              );
            },
          ),
          if (isDesktopPlatform(Theme.of(context).platform))
            _SettingsTile(
              icon: Icons.keyboard_outlined,
              title: l10n.settingsKeyboardShortcuts,
              onTap: () => showShortcutsHelpDialog(context),
            ),
          // A const false in release builds, which leaves the page out.
          if (kDebugMode)
            _SettingsTile(
              icon: Icons.qr_code_scanner_rounded,
              title: l10n.qrScannerDebugTitle,
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const QrScannerDebugPage()),
                );
              },
            ),
          if (AppSettingsScope.maybeOf(context)?.developerOptionsEnabled ??
              false)
            _SettingsTile(
              icon: Icons.developer_mode_outlined,
              title: l10n.settingsDeveloperOptions,
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => const _DeveloperOptionsPage(),
                  ),
                );
              },
            ),
          _SettingsTile(
            icon: Icons.info_outline,
            title: l10n.settingsAbout,
            onTap: _countAboutTap,
          ),
        ],
      ),
    ];
  }

  /// Like Element X, a run of taps on "About" turns on the developer
  /// options, which then show up right above it.
  void _countAboutTap() {
    final settings = AppSettingsScope.maybeRead(context);
    if (settings == null || settings.developerOptionsEnabled) {
      return;
    }
    _aboutTaps++;
    if (_aboutTaps >= developerOptionsTaps) {
      _aboutTaps = 0;
      unawaited(_saveSetting(() => settings.setDeveloperOptionsEnabled(true)));
    }
  }

  Future<void> _openProfileSettings(BuildContext context) async {
    final updatedProfile = await Navigator.of(context).push<AccountProfile>(
      MaterialPageRoute(
        builder: (_) => ProfileSettingsPage(initialProfile: _accountInfo),
      ),
    );

    if (!mounted || updatedProfile == null) {
      return;
    }

    setState(() {
      _hasLoadedAccountInfo = true;
      _accountInfo = updatedProfile;
    });
  }

  Future<void> _performLogout() async {
    final signOut = SignOutScope.of(context);
    final accounts = await AccountsStore.instance.refresh();
    if (!mounted) {
      return;
    }
    final leaving = accounts.where((account) => account.isActive).firstOrNull;
    final next = accounts.where((account) => !account.isActive).firstOrNull;
    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.settingsLogout),
        content: Text(
          leaving != null && next != null
              ? context.l10n.settingsLogoutConfirmationSwitch(
                  leaving.userId,
                  next.userId,
                )
              : context.l10n.settingsLogoutConfirmation,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.settingsLogout),
          ),
        ],
      ),
    );

    if (confirm == true && mounted) {
      setState(() {
        _isLoggingOut = true;
      });
      // Navigation on success is handled by main.dart via `HubEvents.loggedOut`.
      try {
        await signOut.signOut();
      } on HubException catch (error) {
        if (!mounted) return;
        setState(() {
          _isLoggingOut = false;
        });
        showHubErrorSnackBar(
          context,
          context.l10n.settingsLogoutFailed,
          error,
          kind: ErrorVisibility.essential,
        );
      }
    }
  }
}

/// Lets users control local notification preferences.
/// Stays below the settings for as long as what they show is only in memory,
/// which is until a write of the settings works.
class _UnsavedSettingsNotice extends StatelessWidget {
  const _UnsavedSettingsNotice();

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.of(context);
    if (!settings.hasUnsavedChanges) {
      return const SizedBox.shrink();
    }
    final l10n = context.l10n;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: InlineError(l10n.settingsChangesNotSaved),
              ),
            ),
            TextButton(
              onPressed: () => _saveSetting(settings.saveAgain),
              child: Text(l10n.retry),
            ),
          ],
        ),
      ),
    );
  }
}

class _NotificationSettingsPage extends StatelessWidget {
  const _NotificationSettingsPage();

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.of(context);
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsNotifications)),
      bottomNavigationBar: const _UnsavedSettingsNotice(),
      body: SettingsListView(
        children: [
          SettingsGroup(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.notifications_outlined),
                title: Text(l10n.settingsEnableNotifications),
                subtitle: Text(l10n.settingsEnableNotificationsDescription),
                value: settings.notificationsEnabled,
                onChanged: (value) =>
                    _saveSetting(() => settings.setNotificationsEnabled(value)),
              ),
              _PushProviderSection(
                selected: settings.pushProviderKind,
                enabled: settings.notificationsEnabled,
                onSelected: (kind) =>
                    _saveSetting(() => settings.setPushProviderKind(kind)),
              ),
            ],
          ),
          const NotificationRulesGroup(),
          SettingsGroup(
            title: l10n.settingsWhenToNotify,
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.phone_android_outlined),
                title: Text(l10n.settingsNotifyInForeground),
                subtitle: Text(l10n.settingsNotifyInForegroundDescription),
                value: settings.notifyWhenAppInForeground,
                onChanged: settings.notificationsEnabled
                    ? (value) => _saveSetting(
                        () => settings.setNotifyWhenAppInForeground(value),
                      )
                    : null,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.alternate_email),
                title: Text(l10n.settingsMentionsOnly),
                subtitle: Text(l10n.settingsMentionsOnlyDescription),
                value: settings.notifyMentionsOnly,
                onChanged: settings.notificationsEnabled
                    ? (value) => _saveSetting(
                        () => settings.setNotifyMentionsOnly(value),
                      )
                    : null,
              ),
            ],
          ),
          SettingsGroup(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.music_note_outlined),
                title: Text(l10n.settingsChatSounds),
                subtitle: Text(l10n.settingsChatSoundsDescription),
                value: settings.playChatSounds,
                onChanged: (value) =>
                    _saveSetting(() => settings.setPlayChatSounds(value)),
              ),
            ],
          ),
          if (Platform.isAndroid) const FullScreenCallsSetting(),
        ],
      ),
    );
  }
}

/// Radio list of the push transports available on this platform, with an
/// explanation of what each choice means for delivery when the app is closed.
class _PushProviderSection extends StatelessWidget {
  const _PushProviderSection({
    required this.selected,
    required this.enabled,
    required this.onSelected,
  });

  final PushProviderKind selected;
  final bool enabled;
  final ValueChanged<PushProviderKind> onSelected;

  static String _label(AppLocalizations l10n, PushProviderKind kind) {
    return switch (kind) {
      PushProviderKind.disabled => l10n.settingsPushProviderDisabled,
      PushProviderKind.fcm => 'Firebase Cloud Messaging',
    };
  }

  static String _description(AppLocalizations l10n, PushProviderKind kind) {
    return switch (kind) {
      PushProviderKind.disabled => l10n.settingsPushProviderDisabledDescription,
      PushProviderKind.fcm => l10n.settingsPushProviderFcmDescription,
    };
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final kinds = PushProviderKind.supportedOnThisPlatform;
    final l10n = context.l10n;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(
            l10n.settingsPushService,
            style: Theme.of(context).textTheme.titleSmall
                ?.copyWith(color: colorScheme.primary),
          ),
        ),
        RadioGroup<PushProviderKind>(
          groupValue: selected,
          onChanged: (value) {
            if (value != null) {
              onSelected(value);
            }
          },
          child: Column(
            children: [
              for (final kind in kinds)
                RadioListTile<PushProviderKind>(
                  value: kind,
                  enabled: enabled && kinds.length > 1,
                  title: Text(_label(l10n, kind)),
                  subtitle: Text(_description(l10n, kind)),
                ),
            ],
          ),
        ),
        if (kinds.length == 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              l10n.settingsPushUnavailable,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
          ),
      ],
    );
  }
}

/// Lets users adjust preferences that affect the whole application.
class _GeneralSettingsPage extends StatelessWidget {
  const _GeneralSettingsPage();

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsGeneral)),
      bottomNavigationBar: const _UnsavedSettingsNotice(),
      body: SettingsListView(
        children: [
          SettingsGroup(
            title: l10n.settingsTheme,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: SegmentedButton<ThemeMode>(
                  segments: [
                    ButtonSegment(
                      value: ThemeMode.system,
                      icon: const Icon(Icons.brightness_auto_outlined),
                      label: Text(l10n.settingsThemeSystem),
                    ),
                    ButtonSegment(
                      value: ThemeMode.light,
                      icon: const Icon(Icons.light_mode_outlined),
                      label: Text(l10n.settingsThemeLight),
                    ),
                    ButtonSegment(
                      value: ThemeMode.dark,
                      icon: const Icon(Icons.dark_mode_outlined),
                      label: Text(l10n.settingsThemeDark),
                    ),
                  ],
                  selected: {settings.themeMode},
                  onSelectionChanged: (selection) => _saveSetting(
                    () => settings.setThemeMode(selection.single),
                  ),
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.layers_outlined),
                title: Text(l10n.settingsPureBackground),
                subtitle: Text(l10n.settingsPureBackgroundDescription),
                value: settings.usePureBackground,
                onChanged: (value) =>
                    _saveSetting(() => settings.setUsePureBackground(value)),
              ),
            ],
          ),
          SettingsGroup(
            title: l10n.settingsAccentColor,
            children: [
              if (settings.systemAccentColor != null)
                SwitchListTile(
                  secondary: const Icon(Icons.palette_outlined),
                  title: Text(l10n.settingsFollowSystemAccentColor),
                  subtitle: Text(
                    l10n.settingsFollowSystemAccentColorDescription,
                  ),
                  value: settings.followSystemAccentColor,
                  onChanged: (value) => _saveSetting(
                    () => settings.setFollowSystemAccentColor(value),
                  ),
                ),
              _AccentColorPalette(
                selected: settings.accentColor,
                isEnabled:
                    !settings.followSystemAccentColor ||
                    settings.systemAccentColor == null,
                onSelected: (accentColor) =>
                    _saveSetting(() => settings.setAccentColor(accentColor)),
              ),
            ],
          ),
          _LanguageSettingsGroup(
            selected: settings.language,
            onSelected: (language) =>
                _saveSetting(() => settings.setLanguage(language)),
          ),
          const _WindowSettingsGroup(),
          SettingsGroup(
            title: l10n.settingsChat,
            children: [
              _ChatFontScaleCard(
                value: settings.chatFontScale,
                onChanged: (value) =>
                    _saveSetting(() => settings.setChatFontScale(value)),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.code_rounded),
                title: Text(l10n.settingsTreatMessagesAsMarkdown),
                subtitle: Text(l10n.settingsTreatMessagesAsMarkdownDescription),
                value: settings.treatMessagesAsMarkdown,
                onChanged: (value) => _saveSetting(
                  () => settings.setTreatMessagesAsMarkdown(value),
                ),
              ),
              if (isDesktopPlatform(Theme.of(context).platform))
                _SendMessageShortcutSetting(
                  selected: settings.sendMessageShortcut,
                  onSelected: (shortcut) => _saveSetting(
                    () => settings.setSendMessageShortcut(shortcut),
                  ),
                ),
              SwitchListTile(
                secondary: const Icon(Icons.auto_delete_outlined),
                title: Text(l10n.settingsShowDeletedMessages),
                subtitle: Text(l10n.settingsShowDeletedMessagesDescription),
                value: settings.showDeletedMessages,
                onChanged: (value) =>
                    _saveSetting(() => settings.setShowDeletedMessages(value)),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.blur_on_outlined),
                title: Text(l10n.settingsAnimateMessageDeletion),
                subtitle: Text(l10n.settingsAnimateMessageDeletionDescription),
                value: settings.animateMessageDeletion,
                onChanged: (value) => _saveSetting(
                  () => settings.setAnimateMessageDeletion(value),
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.manage_search_outlined),
                title: Text(l10n.settingsUseServerMessageSearch),
                subtitle: Text(l10n.settingsUseServerMessageSearchDescription),
                value: settings.useServerMessageSearch,
                onChanged: (value) => _saveSetting(
                  () => settings.setUseServerMessageSearch(value),
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.gif_box_outlined),
                title: Text(l10n.settingsAutoplayAnimations),
                subtitle: Text(l10n.settingsAutoplayAnimationsDescription),
                value: settings.autoplayAnimations,
                onChanged: (value) =>
                    _saveSetting(() => settings.setAutoplayAnimations(value)),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.extension_off_outlined),
                title: Text(l10n.settingsHideUnknownEvents),
                subtitle: Text(l10n.settingsHideUnknownEventsDescription),
                value: settings.hideUnknownEvents,
                onChanged: (value) =>
                    _saveSetting(() => settings.setHideUnknownEvents(value)),
              ),
              _EmojiSkinToneSetting(
                selected: settings.emojiSkinTone,
                onSelected: (tone) =>
                    _saveSetting(() => settings.setEmojiSkinTone(tone)),
              ),
              DoubleTapReactionSetting(onSave: _saveSetting),
            ],
          ),
          SettingsGroup(
            title: l10n.settingsVoiceMessages,
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.playlist_play_rounded),
                title: Text(l10n.settingsPlayVoiceMessagesInSequence),
                subtitle: Text(
                  l10n.settingsPlayVoiceMessagesInSequenceDescription,
                ),
                value: settings.playVoiceMessagesInSequence,
                onChanged: (value) => _saveSetting(
                  () => settings.setPlayVoiceMessagesInSequence(value),
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.headphones_outlined),
                title: Text(l10n.settingsKeepVoicePlaying),
                subtitle: Text(l10n.settingsKeepVoicePlayingDescription),
                value: settings.keepVoicePlayingOutsideRoom,
                onChanged: (value) => _saveSetting(
                  () => settings.setKeepVoicePlayingOutsideRoom(value),
                ),
              ),
              _VoicePlaybackSpeedSetting(
                selected: settings.voicePlaybackSpeed,
                onSelected: (speed) =>
                    _saveSetting(() => settings.setVoicePlaybackSpeed(speed)),
              ),
            ],
          ),
          SettingsGroup(
            title: l10n.settingsPrivacy,
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.visibility_outlined),
                title: Text(l10n.settingsShareOnlineStatus),
                subtitle: Text(l10n.settingsShareOnlineStatusDescription),
                value: settings.shareOnlineStatus,
                onChanged: (value) =>
                    _saveSetting(() => settings.setShareOnlineStatus(value)),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.done_all),
                title: Text(l10n.settingsSendReadReceipts),
                subtitle: Text(l10n.settingsSendReadReceiptsDescription),
                value: settings.sendReadReceipts,
                onChanged: (value) =>
                    _saveSetting(() => settings.setSendReadReceipts(value)),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.keyboard_outlined),
                title: Text(l10n.settingsSendTypingNotifications),
                subtitle: Text(l10n.settingsSendTypingNotificationsDescription),
                value: settings.sendTypingNotifications,
                onChanged: (value) => _saveSetting(
                  () => settings.setSendTypingNotifications(value),
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.link),
                title: Text(l10n.settingsLinkPreviewsInUnencryptedRooms),
                subtitle: Text(
                  l10n.settingsLinkPreviewsInUnencryptedRoomsDescription,
                ),
                value: settings.linkPreviewsIn(encrypted: false),
                onChanged: (value) => _saveSetting(
                  () => settings.setLinkPreviewsIn(value, encrypted: false),
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.enhanced_encryption_outlined),
                title: Text(l10n.settingsLinkPreviewsInEncryptedRooms),
                subtitle: Text(
                  l10n.settingsLinkPreviewsInEncryptedRoomsDescription,
                ),
                value: settings.linkPreviewsIn(encrypted: true),
                onChanged: (value) => _saveSetting(
                  () => settings.setLinkPreviewsIn(value, encrypted: true),
                ),
              ),
            ],
          ),
          if (!settings.hasLoaded)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: LinearProgressIndicator(color: colorScheme.primary),
            ),
        ],
      ),
    );
  }
}

/// Picks which Enter combination sends from a hardware keyboard, so only
/// desktop shows it.
/// Settings for those who work on Meteor or debug it, shown only once turned
/// on from "About".
class _DeveloperOptionsPage extends StatelessWidget {
  const _DeveloperOptionsPage();

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.of(context);
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsDeveloperOptions)),
      bottomNavigationBar: const _UnsavedSettingsNotice(),
      body: SettingsListView(
        children: [
          SettingsGroup(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.developer_mode_outlined),
                title: Text(l10n.settingsDeveloperOptionsSwitch),
                subtitle: Text(l10n.settingsDeveloperOptionsSwitchDescription),
                value: settings.developerOptionsEnabled,
                onChanged: (value) {
                  unawaited(
                    _saveSetting(
                      () => settings.setDeveloperOptionsEnabled(value),
                    ),
                  );
                  if (!value) {
                    Navigator.of(context).pop();
                  }
                },
              ),
            ],
          ),
          SettingsGroup(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.bug_report_outlined),
                title: Text(l10n.settingsShowMoreErrorMessages),
                subtitle: Text(l10n.settingsShowMoreErrorMessagesDescription),
                value: settings.showMoreErrorMessages,
                onChanged: (value) => _saveSetting(
                  () => settings.setShowMoreErrorMessages(value),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SendMessageShortcutSetting extends StatelessWidget {
  const _SendMessageShortcutSetting({
    required this.selected,
    required this.onSelected,
  });

  final SendMessageShortcut selected;
  final ValueChanged<SendMessageShortcut> onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final platform = Theme.of(context).platform;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.keyboard_return_rounded),
          title: Text(l10n.settingsSendMessageShortcut),
        ),
        RadioGroup<SendMessageShortcut>(
          groupValue: selected,
          onChanged: (value) {
            if (value != null) {
              onSelected(value);
            }
          },
          child: Column(
            children: [
              for (final shortcut in SendMessageShortcut.values)
                RadioListTile<SendMessageShortcut>(
                  value: shortcut,
                  title: Text(
                    l10n.settingsSendMessageShortcutOption(
                      shortcut.keyLabels(platform).send,
                      shortcut.keyLabels(platform).newLine,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Picks how fast voice and audio messages play; the player bar steps
/// through the same speeds.
class _VoicePlaybackSpeedSetting extends StatelessWidget {
  const _VoicePlaybackSpeedSetting({
    required this.selected,
    required this.onSelected,
  });

  final VoicePlaybackSpeed selected;
  final ValueChanged<VoicePlaybackSpeed> onSelected;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.speed_rounded),
          title: Text(context.l10n.settingsVoicePlaybackSpeed),
          subtitle: Text(context.l10n.settingsVoicePlaybackSpeedDescription),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: SegmentedButton<VoicePlaybackSpeed>(
            showSelectedIcon: false,
            segments: [
              for (final speed in VoicePlaybackSpeed.values)
                ButtonSegment(value: speed, label: Text(speed.label)),
            ],
            selected: {selected},
            onSelectionChanged: (selection) => onSelected(selection.single),
          ),
        ),
      ],
    );
  }
}

/// Picks the skin tone of picker emoji and quick reactions, each segment
/// showing it on a raised hand.
class _EmojiSkinToneSetting extends StatelessWidget {
  const _EmojiSkinToneSetting({
    required this.selected,
    required this.onSelected,
  });

  final EmojiSkinTone selected;
  final ValueChanged<EmojiSkinTone> onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final hand = EmojiCatalog.entry('✋')!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.back_hand_outlined),
          title: Text(l10n.settingsEmojiSkinTone),
          subtitle: Text(l10n.settingsEmojiSkinToneDescription),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: SegmentedButton<EmojiSkinTone>(
            showSelectedIcon: false,
            // Six segments leave each one too narrow on phones for the
            // default padding around a color emoji.
            style: const ButtonStyle(
              padding: WidgetStatePropertyAll(
                EdgeInsets.symmetric(horizontal: 8),
              ),
            ),
            segments: [
              for (final tone in EmojiSkinTone.values)
                ButtonSegment(
                  value: tone,
                  tooltip: tone.label(l10n),
                  icon: Semantics(
                    label: tone.label(l10n),
                    excludeSemantics: true,
                    child: EmojiGlyph(hand.withSkinTone(tone), size: 20),
                  ),
                ),
            ],
            selected: {selected},
            onSelectionChanged: (selection) => onSelected(selection.single),
          ),
        ),
      ],
    );
  }
}

/// Picks the UI language; each language is named in its own language so it
/// stays recognizable whatever the current one is.
class _LanguageSettingsGroup extends StatelessWidget {
  const _LanguageSettingsGroup({
    required this.selected,
    required this.onSelected,
  });

  final AppLanguage selected;
  final ValueChanged<AppLanguage> onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return SettingsGroup(
      title: l10n.settingsLanguage,
      children: [
        RadioGroup<AppLanguage>(
          groupValue: selected,
          onChanged: (value) {
            if (value != null) {
              onSelected(value);
            }
          },
          child: Column(
            children: [
              for (final language in AppLanguage.values)
                RadioListTile<AppLanguage>(
                  value: language,
                  title: Text(switch (language) {
                    AppLanguage.system => l10n.settingsLanguageFollowSystem,
                    AppLanguage.english => 'English',
                    AppLanguage.simplifiedChinese => '简体中文',
                  }),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// GNU/Linux-only window options, applied by the GTK runner on next launch.
class _WindowSettingsGroup extends StatelessWidget {
  const _WindowSettingsGroup();

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: LinuxWindowFrame.state,
      builder: (context, state, _) {
        if (state == null) {
          return const SizedBox.shrink();
        }

        return SettingsGroup(
          title: context.l10n.settingsWindow,
          children: [
            SwitchListTile(
              secondary: const Icon(Icons.web_asset_outlined),
              title: Text(context.l10n.settingsUseSystemTitleBar),
              subtitle: Text(
                state.needsRestart
                    ? context.l10n.settingsRestartToApply
                    : context.l10n.settingsUseSystemTitleBarDescription,
              ),
              value: state.useSystemTitleBar,
              onChanged: (value) => _saveSetting(
                () => LinuxWindowFrame.setUseSystemTitleBar(value),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _ChatFontScaleCard extends StatefulWidget {
  const _ChatFontScaleCard({required this.value, required this.onChanged});

  final double value;
  final Future<void> Function(double value) onChanged;

  @override
  State<_ChatFontScaleCard> createState() => _ChatFontScaleCardState();
}

class _ChatFontScaleCardState extends State<_ChatFontScaleCard> {
  late double _draftScale = widget.value;
  bool _isDragging = false;
  bool _isSaving = false;

  @override
  void didUpdateWidget(covariant _ChatFontScaleCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_isDragging && widget.value != oldWidget.value) {
      _draftScale = widget.value;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final percent = (_draftScale * 100).round();
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(
                  Icons.format_size_rounded,
                  color: colorScheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.settingsChatFontSize,
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      l10n.settingsChatFontSizeDescription,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: 58,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: _isSaving
                      ? SizedBox.square(
                          dimension: 22,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: colorScheme.primary,
                          ),
                        )
                      : Text(
                          '$percent%',
                          style: textTheme.titleMedium?.copyWith(
                            color: colorScheme.primary,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: colorScheme.surface,
              borderRadius: BorderRadius.circular(20),
            ),
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  radius: 14,
                  backgroundColor: colorScheme.secondaryContainer,
                  child: Text(
                    'M',
                    style: _scaledPreviewTextStyle(
                      textTheme.labelMedium?.copyWith(
                        color: colorScheme.onSecondaryContainer,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.settingsFontPreviewTitle,
                        style: _scaledPreviewTextStyle(
                          textTheme.labelMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        l10n.settingsFontPreviewText,
                        style: _scaledPreviewTextStyle(
                          textTheme.bodyMedium?.copyWith(
                            height: 1.3,
                            color: colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Slider(
            min: AppSettingsController.minChatFontScale,
            max: AppSettingsController.maxChatFontScale,
            divisions:
                ((AppSettingsController.maxChatFontScale -
                            AppSettingsController.minChatFontScale) /
                        0.05)
                    .round(),
            label: '$percent%',
            value: _draftScale.clamp(
              AppSettingsController.minChatFontScale,
              AppSettingsController.maxChatFontScale,
            ),
            onChanged: _handleScaleChanged,
            onChangeStart: (_) {
              _isDragging = true;
            },
            onChangeEnd: (value) {
              _isDragging = false;
              unawaited(_persistScale(value));
            },
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    l10n.settingsFontSizeSmall,
                    style: textTheme.labelSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  child: FractionallySizedBox(
                    widthFactor:
                        0.3, // 1.0 is 30% of the way between 0.85 and 1.35
                    alignment: Alignment.centerLeft,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: FractionalTranslation(
                        translation: const Offset(0.5, 0),
                        child: Text(
                          l10n.settingsFontSizeDefault,
                          style: textTheme.labelSmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: Text(
                    l10n.settingsFontSizeLarge,
                    style: textTheme.labelSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed:
                  (_draftScale - AppSettingsController.defaultChatFontScale)
                          .abs() <
                      0.005
                  ? null
                  : _resetScale,
              icon: const Icon(Icons.restart_alt_rounded),
              label: Text(l10n.settingsFontSizeReset),
            ),
          ),
        ],
      ),
    );
  }

  TextStyle? _scaledPreviewTextStyle(TextStyle? style) {
    if (style == null) {
      return null;
    }
    final fontSize = style.fontSize;
    if (fontSize == null) {
      return style;
    }
    return style.copyWith(fontSize: fontSize * _draftScale);
  }

  void _handleScaleChanged(double value) {
    setState(() {
      _draftScale = AppSettingsController.normalizeChatFontScale(value);
    });
  }

  void _resetScale() {
    final defaultScale = AppSettingsController.defaultChatFontScale;
    setState(() {
      _draftScale = defaultScale;
    });
    unawaited(_persistScale(defaultScale));
  }

  Future<void> _persistScale(double value) async {
    final normalizedValue = AppSettingsController.normalizeChatFontScale(value);
    setState(() {
      _isSaving = true;
      _draftScale = normalizedValue;
    });
    await widget.onChanged(normalizedValue);
    if (!mounted) {
      return;
    }
    setState(() {
      _isSaving = false;
    });
  }
}

/// The preset accent colors. It stays visible but disabled while the system
/// colors are followed, so the manual choice that comes back when turning
/// that off is still apparent.
class _AccentColorPalette extends StatelessWidget {
  const _AccentColorPalette({
    required this.selected,
    required this.isEnabled,
    required this.onSelected,
  });

  final AppAccentColor selected;
  final bool isEnabled;
  final ValueChanged<AppAccentColor> onSelected;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: AnimatedOpacity(
        duration: Motion.of(context).short3,
        opacity: isEnabled ? 1 : 0.38,
        child: Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (final accentColor in AppAccentColor.values)
              _AccentColorButton(
                accentColor: accentColor,
                isSelected: selected == accentColor,
                onTap: isEnabled ? () => onSelected(accentColor) : null,
              ),
          ],
        ),
      ),
    );
  }
}

class _AccentColorButton extends StatelessWidget {
  const _AccentColorButton({
    required this.accentColor,
    required this.isSelected,
    required this.onTap,
  });

  final AppAccentColor accentColor;
  final bool isSelected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foregroundColor = ContentColors.foregroundOn(accentColor.seedColor);

    final l10n = context.l10n;
    final label = accentColor.label(l10n);

    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        enabled: onTap != null,
        selected: isSelected,
        label: l10n.accentColorSemanticLabel(label),
        child: InkResponse(
          onTap: onTap,
          customBorder: const CircleBorder(),
          radius: 28,
          child: AnimatedContainer(
            duration: Motion.of(context).short3,
            width: 44,
            height: 44,
            decoration: ShapeDecoration(
              color: accentColor.seedColor,
              shape: CircleBorder(
                side: BorderSide(
                  color: isSelected
                      ? colorScheme.onSurface
                      : colorScheme.outlineVariant,
                  width: isSelected ? 3 : 1,
                ),
              ),
            ),
            child: isSelected
                ? Icon(Icons.check, color: foregroundColor, size: 22)
                : null,
          ),
        ),
      ),
    );
  }
}

class _AccountHeader extends StatelessWidget {
  final AccountProfile? accountInfo;
  final bool isLoading;

  const _AccountHeader({required this.accountInfo, required this.isLoading});

  void _copyToClipboard(BuildContext context, String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(context.l10n.settingsIdCopied)));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final matrixId = switch ((isLoading, accountInfo)) {
      (true, _) => l10n.settingsLoading,
      (false, final AccountProfile info) => info.matrixId,
      (false, null) => l10n.settingsUnavailable,
    };
    final displayName = switch ((isLoading, accountInfo)) {
      (true, _) => l10n.settingsLoading,
      (false, final AccountProfile info) => info.displayName,
      (false, null) => l10n.settingsAccountUnavailable,
    };

    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: Row(
        children: [
          switch (accountInfo) {
            final AccountProfile info => Avatar(
              name: info.displayName,
              avatarUrl: info.avatarUrl,
              presenceUserId: info.matrixId,
              radius: 32,
            ),
            null => const AvatarPlaceholder(radius: 32),
          },
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  displayName,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        matrixId,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.copy, size: 18),
                      onPressed: accountInfo == null
                          ? null
                          : () => _copyToClipboard(context, matrixId),
                      tooltip: l10n.settingsCopyId,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final IconData trailingIcon;
  final VoidCallback onTap;

  const _SettingsTile({
    required this.icon,
    required this.title,
    required this.onTap,
    this.trailingIcon = Icons.chevron_right,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      trailing: Icon(trailingIcon),
      onTap: onTap,
    );
  }
}

class _LogoutButton extends StatelessWidget {
  final bool isLoading;
  final VoidCallback onLogout;

  const _LogoutButton({required this.isLoading, required this.onLogout});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(Icons.logout, color: Theme.of(context).colorScheme.error),
      title: Text(
        context.l10n.settingsLogout,
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
      trailing: isLoading
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : null,
      onTap: isLoading ? null : onLogout,
    );
  }
}

@visibleForTesting
Widget generalSettingsPageForTesting() => const _GeneralSettingsPage();

@visibleForTesting
Widget notificationSettingsPageForTesting() =>
    const _NotificationSettingsPage();
