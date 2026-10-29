import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/models/account_profile.dart';
import 'package:meteor/pages/account_page.dart';
import 'package:meteor/pages/devices_page.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/pages/ignored_users_page.dart';
import 'package:meteor/pages/profile_settings_page.dart';
import 'package:meteor/services/linux_window_frame.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/push/push_manager.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/settings_group.dart';

/// A full-screen settings page that displays user account information
/// and various application settings.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  AccountProfile? _accountInfo;
  bool _hasLoadedAccountInfo = false;
  bool _isLoggingOut = false;

  @override
  void initState() {
    super.initState();
    final cachedProfile = AccountInfoStore.instance.profile;
    _accountInfo = cachedProfile;
    _hasLoadedAccountInfo = cachedProfile != null;
    unawaited(_loadAccountInfo());
  }

  Future<void> _loadAccountInfo() async {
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
      appBar: AppBar(title: const Text('Settings')),
      body: SettingsListView(
        children: [
          _AccountHeader(
            accountInfo: _accountInfo,
            isLoading: !_hasLoadedAccountInfo,
          ),
          ..._buildSettingsGroups(context),
          SettingsGroup(
            children: [
              _LogoutButton(isLoading: _isLoggingOut, onLogout: _performLogout),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _buildSettingsGroups(BuildContext context) {
    return [
      SettingsGroup(
        title: 'Account',
        children: [
          _SettingsTile(
            icon: Icons.person_outline,
            title: 'Profile',
            onTap: () => _openProfileSettings(context),
          ),
          _SettingsTile(
            icon: Icons.manage_accounts_outlined,
            title: 'Account',
            onTap: () {
              Navigator.of(context)
                  .push(MaterialPageRoute(builder: (_) => const AccountPage()));
            },
          ),
          _SettingsTile(
            icon: Icons.devices_outlined,
            title: 'Devices',
            onTap: () {
              Navigator.of(context)
                  .push(MaterialPageRoute(builder: (_) => const DevicesPage()));
            },
          ),
          _SettingsTile(
            icon: Icons.lock_outline,
            title: 'Encryption',
            onTap: () {
              Navigator.of(
                context,
              ).push(MaterialPageRoute(builder: (_) => const EncryptionPage()));
            },
          ),
          _SettingsTile(
            icon: Icons.block_outlined,
            title: 'Blocked users',
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const IgnoredUsersPage()),
              );
            },
          ),
        ],
      ),
      SettingsGroup(
        title: 'App',
        children: [
          _SettingsTile(
            icon: Icons.settings_outlined,
            title: 'General',
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const _GeneralSettingsPage()),
              );
            },
          ),
          _SettingsTile(
            icon: Icons.notifications_outlined,
            title: 'Notifications',
            onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const _NotificationSettingsPage(),
                ),
              );
            },
          ),
          _SettingsTile(
            icon: Icons.info_outline,
            title: 'About',
            onTap: () {
              // TODO: Implement About page
            },
          ),
        ],
      ),
    ];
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
    final pushManager = PushManagerScope.of(context);
    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Logout'),
        content: const Text(
          'Are you sure you want to logout? Your local chat history will be cleared.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              'Logout',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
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
        // Remove the pusher while the access token is still valid so this
        // device stops receiving pushes for the account it just left.
        await pushManager.unregisterForLogout();
        await Hub.logout();
        AccountInfoStore.instance.clear();
      } on HubException {
        if (!mounted) return;
        setState(() {
          _isLoggingOut = false;
        });
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Logout failed')));
      }
    }
  }
}

/// Lets users control local notification preferences.
class _NotificationSettingsPage extends StatelessWidget {
  const _NotificationSettingsPage();

  Future<void> _setNotificationsEnabled(
    BuildContext context,
    AppSettingsController settings,
    bool enabled,
  ) async {
    try {
      await settings.setNotificationsEnabled(enabled);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save notification setting')),
      );
    }
  }

  Future<void> _setNotifyWhenAppInForeground(
    BuildContext context,
    AppSettingsController settings,
    bool enabled,
  ) async {
    try {
      await settings.setNotifyWhenAppInForeground(enabled);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save notification setting')),
      );
    }
  }

  Future<void> _setNotifyMentionsOnly(
    BuildContext context,
    AppSettingsController settings,
    bool enabled,
  ) async {
    try {
      await settings.setNotifyMentionsOnly(enabled);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save notification setting')),
      );
    }
  }

  Future<void> _setPushProviderKind(
    BuildContext context,
    AppSettingsController settings,
    PushProviderKind kind,
  ) async {
    try {
      await settings.setPushProviderKind(kind);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save push setting')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('Notifications')),
      body: SettingsListView(
        children: [
          SettingsGroup(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.notifications_outlined),
                title: const Text('Enable notifications'),
                subtitle: const Text(
                  'Show system notifications for new messages',
                ),
                value: settings.notificationsEnabled,
                onChanged: (value) =>
                    _setNotificationsEnabled(context, settings, value),
              ),
              _PushProviderSection(
                selected: settings.pushProviderKind,
                enabled: settings.notificationsEnabled,
                onSelected: (kind) =>
                    _setPushProviderKind(context, settings, kind),
              ),
            ],
          ),
          SettingsGroup(
            title: 'When to notify',
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.phone_android_outlined),
                title: const Text('Notify while using the app'),
                subtitle: const Text(
                  'Also notify for rooms you are not currently viewing',
                ),
                value: settings.notifyWhenAppInForeground,
                onChanged: settings.notificationsEnabled
                    ? (value) => _setNotifyWhenAppInForeground(
                        context,
                        settings,
                        value,
                      )
                    : null,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.alternate_email),
                title: const Text('Mentions only'),
                subtitle: const Text(
                  'Only notify for messages that mention you',
                ),
                value: settings.notifyMentionsOnly,
                onChanged: settings.notificationsEnabled
                    ? (value) =>
                          _setNotifyMentionsOnly(context, settings, value)
                    : null,
              ),
            ],
          ),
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

  static String _description(PushProviderKind kind) {
    return switch (kind) {
      PushProviderKind.disabled => 'Notifications only while Meteor is running',
      PushProviderKind.fcm =>
        'Deliver notifications through Google/Apple push services while '
            'Meteor is closed',
    };
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final kinds = PushProviderKind.supportedOnThisPlatform;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(
            'Push service',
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
                  title: Text(kind.label),
                  subtitle: Text(_description(kind)),
                ),
            ],
          ),
        ),
        if (kinds.length == 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              'Push delivery is not available on this platform yet.',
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

  Future<void> _selectThemeMode(
    BuildContext context,
    AppSettingsController settings,
    ThemeMode themeMode,
  ) async {
    try {
      await settings.setThemeMode(themeMode);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save theme setting')),
      );
    }
  }

  Future<void> _selectAccentColor(
    BuildContext context,
    AppSettingsController settings,
    AppAccentColor accentColor,
  ) async {
    try {
      await settings.setAccentColor(accentColor);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save accent color')),
      );
    }
  }

  Future<void> _setUsePureBackground(
    BuildContext context,
    AppSettingsController settings,
    bool usePureBackground,
  ) async {
    try {
      await settings.setUsePureBackground(usePureBackground);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save background setting')),
      );
    }
  }

  Future<void> _setShareOnlineStatus(
    BuildContext context,
    AppSettingsController settings,
    bool shareOnlineStatus,
  ) async {
    try {
      await settings.setShareOnlineStatus(shareOnlineStatus);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save online status setting')),
      );
    }
  }

  Future<void> _setChatFontScale(
    BuildContext context,
    AppSettingsController settings,
    double chatFontScale,
  ) async {
    try {
      await settings.setChatFontScale(chatFontScale);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save font size setting')),
      );
    }
  }

  Future<void> _setTreatMessagesAsMarkdown(
    BuildContext context,
    AppSettingsController settings,
    bool treatMessagesAsMarkdown,
  ) async {
    try {
      await settings.setTreatMessagesAsMarkdown(treatMessagesAsMarkdown);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save Markdown setting')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.of(context);
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('General')),
      body: SettingsListView(
        children: [
          SettingsGroup(
            title: 'Theme',
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: SegmentedButton<ThemeMode>(
                  segments: const [
                    ButtonSegment(
                      value: ThemeMode.system,
                      icon: Icon(Icons.brightness_auto_outlined),
                      label: Text('System'),
                    ),
                    ButtonSegment(
                      value: ThemeMode.light,
                      icon: Icon(Icons.light_mode_outlined),
                      label: Text('Light'),
                    ),
                    ButtonSegment(
                      value: ThemeMode.dark,
                      icon: Icon(Icons.dark_mode_outlined),
                      label: Text('Dark'),
                    ),
                  ],
                  selected: {settings.themeMode},
                  onSelectionChanged: (selection) =>
                      _selectThemeMode(context, settings, selection.single),
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.layers_outlined),
                title: const Text('Pure background'),
                subtitle: const Text(
                  'Use white or black instead of a tinted background',
                ),
                value: settings.usePureBackground,
                onChanged: (value) =>
                    _setUsePureBackground(context, settings, value),
              ),
            ],
          ),
          SettingsGroup(
            title: 'Accent color',
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    for (final accentColor in AppAccentColor.values)
                      _AccentColorButton(
                        accentColor: accentColor,
                        isSelected: settings.accentColor == accentColor,
                        onTap: () =>
                            _selectAccentColor(context, settings, accentColor),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const _WindowSettingsGroup(),
          SettingsGroup(
            title: 'Chat',
            children: [
              _ChatFontScaleCard(
                value: settings.chatFontScale,
                onChanged: (value) =>
                    _setChatFontScale(context, settings, value),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.code_rounded),
                title: const Text('Treat messages as Markdown'),
                subtitle: const Text(
                  'Format **bold**, _italic_, `code` and more when sending',
                ),
                value: settings.treatMessagesAsMarkdown,
                onChanged: (value) =>
                    _setTreatMessagesAsMarkdown(context, settings, value),
              ),
            ],
          ),
          SettingsGroup(
            title: 'Privacy',
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.visibility_outlined),
                title: const Text('Share online status'),
                subtitle: const Text(
                  'Let people see when you are online or idle. '
                  'When off, you appear offline',
                ),
                value: settings.shareOnlineStatus,
                onChanged: (value) =>
                    _setShareOnlineStatus(context, settings, value),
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

/// GNU/Linux-only window options, applied by the GTK runner on next launch.
class _WindowSettingsGroup extends StatelessWidget {
  const _WindowSettingsGroup();

  Future<void> _setUseSystemTitleBar(
    BuildContext context,
    bool useSystemTitleBar,
  ) async {
    try {
      await LinuxWindowFrame.setUseSystemTitleBar(useSystemTitleBar);
    } catch (_) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save title bar setting')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: LinuxWindowFrame.state,
      builder: (context, state, _) {
        if (state == null) {
          return const SizedBox.shrink();
        }

        return SettingsGroup(
          title: 'Window',
          children: [
            SwitchListTile(
              secondary: const Icon(Icons.web_asset_outlined),
              title: const Text('Use system title bar'),
              subtitle: Text(
                state.needsRestart
                    ? 'Restart Meteor to apply this change'
                    : 'Let the desktop draw the title bar instead of '
                          'matching the app colors. Applies after restart',
              ),
              value: state.useSystemTitleBar,
              onChanged: (value) => _setUseSystemTitleBar(context, value),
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
                      'Chat font size',
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Multiplies the system text size in chat rooms',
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
                        'Message preview',
                        style: _scaledPreviewTextStyle(
                          textTheme.labelMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'The quick brown fox jumps over the lazy dog.',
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
                    'Small',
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
                          'Default',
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
                    'Large',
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
              label: const Text('Reset'),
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

class _AccentColorButton extends StatelessWidget {
  const _AccentColorButton({
    required this.accentColor,
    required this.isSelected,
    required this.onTap,
  });

  final AppAccentColor accentColor;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foregroundColor =
        ThemeData.estimateBrightnessForColor(accentColor.seedColor) ==
            Brightness.dark
        ? Colors.white
        : Colors.black;

    return Tooltip(
      message: accentColor.label,
      child: Semantics(
        button: true,
        selected: isSelected,
        label: '${accentColor.label} accent color',
        child: InkResponse(
          onTap: onTap,
          customBorder: const CircleBorder(),
          radius: 28,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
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
        .showSnackBar(const SnackBar(content: Text('ID copied to clipboard')));
  }

  @override
  Widget build(BuildContext context) {
    final matrixId = switch ((isLoading, accountInfo)) {
      (true, _) => 'Loading...',
      (false, final AccountProfile info) => info.matrixId,
      (false, null) => 'Unavailable',
    };
    final displayName = switch ((isLoading, accountInfo)) {
      (true, _) => 'Loading...',
      (false, final AccountProfile info) => info.displayName,
      (false, null) => 'Account unavailable',
    };

    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: Row(
        children: [
          Avatar(
            name: displayName,
            avatarUrl: accountInfo?.avatarUrl,
            presenceUserId: accountInfo?.matrixId,
            radius: 32,
          ),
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
                          color: Theme.of(context).colorScheme.outline,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.copy, size: 18),
                      onPressed: accountInfo == null
                          ? null
                          : () => _copyToClipboard(context, matrixId),
                      tooltip: 'Copy ID',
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
  final VoidCallback onTap;

  const _SettingsTile({
    required this.icon,
    required this.title,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      trailing: const Icon(Icons.chevron_right),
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
        'Logout',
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
