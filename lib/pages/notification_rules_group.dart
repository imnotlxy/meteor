/// The account's notification rules on the notifications settings page: what
/// direct and group chats notify for by default, and the switches for
/// `@room`, invites and calls. They live in the account's push rules on the
/// server, so they hold on every device and in other clients.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/notification_defaults.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/motion_reveal.dart';

/// Shows the rules as the hub last told them, which follows changes made on
/// other devices while the page is open. Failures show inline.
class NotificationRulesGroup extends StatefulWidget {
  const NotificationRulesGroup({super.key});

  @override
  State<NotificationRulesGroup> createState() => _NotificationRulesGroupState();
}

class _NotificationRulesGroupState extends State<NotificationRulesGroup> {
  late final StreamSubscription<NotificationDefaults> _updates;
  NotificationDefaults? _defaults;
  bool _loadFailed = false;
  NotificationSwitch? _savingSwitch;
  String? _saveError;

  @override
  void initState() {
    super.initState();
    _updates = HubEvents.notificationDefaults.listen(
      (defaults) => setState(() {
        _defaults = defaults;
        _loadFailed = false;
      }),
    );
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_updates.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final defaults = await Hub.notificationDefaults();
      // An update that came in meanwhile is at least as new.
      if (mounted && _defaults == null) setState(() => _defaults = defaults);
    } on HubException {
      if (mounted && _defaults == null) setState(() => _loadFailed = true);
    }
  }

  Future<void> _setSwitch(NotificationSwitch rule, bool enabled) async {
    setState(() {
      _savingSwitch = rule;
      _saveError = null;
    });
    String? error;
    try {
      await Hub.setNotificationSwitch(rule, enabled);
    } on HubException catch (exception) {
      if (mounted) {
        final l10n = context.l10n;
        error = hubErrorMessage(
          l10n,
          l10n.notificationRulesSaveFailed,
          exception,
        );
      }
    }
    if (!mounted) return;
    setState(() {
      _savingSwitch = null;
      _saveError = error;
    });
  }

  Future<void> _pickMode(ChatKind chats) async {
    final defaults = _defaults;
    if (defaults == null) return;
    setState(() => _saveError = null);
    await showDialog<void>(
      context: context,
      builder: (context) => DefaultNotificationModeDialog(
        chats: chats,
        current: defaults.modeOf(chats),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final defaults = _defaults;
    final saveError = _saveError;

    return SettingsGroup(
      title: l10n.notificationRulesTitle,
      children: [
        _GroupNote(l10n.notificationRulesDescription),
        if (defaults == null && _loadFailed)
          _Padded(InlineError(l10n.notificationRulesLoadFailed))
        else if (defaults == null)
          const _Padded(LinearProgressIndicator())
        else ...[
          for (final chats in ChatKind.values)
            _ChatDefaultTile(
              chats: chats,
              mode: defaults.modeOf(chats),
              onTap: () => _pickMode(chats),
            ),
          for (final rule in NotificationSwitch.values)
            if (defaults.switchOf(rule) case final enabled?)
              _SwitchTile(
                rule: rule,
                enabled: enabled,
                saving: _savingSwitch == rule,
                onChanged: _savingSwitch == null
                    ? (value) => _setSwitch(rule, value)
                    : null,
              ),
        ],
        if (saveError != null) _Padded(InlineError(saveError)),
      ],
    );
  }
}

class _GroupNote extends StatelessWidget {
  const _GroupNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    );
  }
}

class _Padded extends StatelessWidget {
  const _Padded(this.child);

  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    child: child,
  );
}

String _chatsLabel(AppLocalizations l10n, ChatKind chats) => switch (chats) {
  ChatKind.direct => l10n.notificationRulesDirectChats,
  ChatKind.group => l10n.notificationRulesGroupChats,
};

class _ChatDefaultTile extends StatelessWidget {
  const _ChatDefaultTile({
    required this.chats,
    required this.mode,
    required this.onTap,
  });

  final ChatKind chats;
  final DefaultNotificationMode mode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final subtitle = switch (mode) {
      DefaultNotificationMode.allMessages =>
        l10n.roomNotificationModeAllMessages,
      DefaultNotificationMode.mentionsOnly =>
        l10n.roomNotificationModeMentionsOnly,
      DefaultNotificationMode.mismatched => l10n.notificationRulesMismatched,
    };

    return ListTile(
      leading: Icon(switch (chats) {
        ChatKind.direct => Icons.person_outline,
        ChatKind.group => Icons.groups_outlined,
      }),
      title: Text(_chatsLabel(l10n, chats)),
      subtitle: Text(
        subtitle,
        style: mode == DefaultNotificationMode.mismatched
            ? TextStyle(color: colorScheme.error)
            : null,
      ),
      trailing: mode == DefaultNotificationMode.mismatched
          ? Icon(Icons.warning_amber_outlined, color: colorScheme.error)
          : const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

class _SwitchTile extends StatelessWidget {
  const _SwitchTile({
    required this.rule,
    required this.enabled,
    required this.saving,
    required this.onChanged,
  });

  final NotificationSwitch rule;
  final bool enabled;
  final bool saving;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final (icon, title, description) = switch (rule) {
      NotificationSwitch.roomMentions => (
        Icons.campaign_outlined,
        l10n.notificationRulesRoomMentions,
        l10n.notificationRulesRoomMentionsDescription,
      ),
      NotificationSwitch.invites => (
        Icons.mail_outline,
        l10n.notificationRulesInvites,
        l10n.notificationRulesInvitesDescription,
      ),
      NotificationSwitch.calls => (
        Icons.call_outlined,
        l10n.notificationRulesCalls,
        l10n.notificationRulesCallsDescription,
      ),
    };

    return SwitchListTile(
      secondary: saving
          ? const SizedBox.square(
              dimension: 24,
              child: Padding(
                padding: EdgeInsets.all(2),
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          : Icon(icon),
      title: Text(title),
      subtitle: Text(description),
      value: enabled,
      onChanged: onChanged,
    );
  }
}

/// Lets the user pick what a kind of chat notifies for and saves it before
/// closing, like the per-room picker. Picking either mode also mends rules
/// that disagree, since it writes the encrypted and the unencrypted ones.
class DefaultNotificationModeDialog extends StatefulWidget {
  const DefaultNotificationModeDialog({
    super.key,
    required this.chats,
    required this.current,
  });

  final ChatKind chats;
  final DefaultNotificationMode current;

  @override
  State<DefaultNotificationModeDialog> createState() =>
      _DefaultNotificationModeDialogState();
}

class _DefaultNotificationModeDialogState
    extends State<DefaultNotificationModeDialog> {
  static const _choices = [
    DefaultNotificationMode.allMessages,
    DefaultNotificationMode.mentionsOnly,
  ];

  late DefaultNotificationMode _savedMode = widget.current;
  late final StreamSubscription<NotificationDefaults> _updates;
  DefaultNotificationMode? _savingMode;
  String? _error;

  @override
  void initState() {
    super.initState();
    _updates = HubEvents.notificationDefaults.listen((defaults) {
      final mode = defaults.modeOf(widget.chats);
      if (mode != _savedMode) setState(() => _savedMode = mode);
    });
  }

  @override
  void dispose() {
    unawaited(_updates.cancel());
    super.dispose();
  }

  Future<void> _select(DefaultNotificationMode mode) async {
    if (_savingMode != null) return;
    setState(() {
      _savingMode = mode;
      _error = null;
    });
    HubException? error;
    try {
      await Hub.setDefaultNotificationMode(widget.chats, mode);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    final l10n = context.l10n;
    setState(() {
      _savingMode = null;
      _error = hubErrorMessage(l10n, l10n.notificationRulesSaveFailed, error!);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final savingMode = _savingMode;
    final mismatched = _savedMode == DefaultNotificationMode.mismatched;

    return AlertDialog(
      title: Text(_chatsLabel(l10n, widget.chats)),
      contentPadding: const EdgeInsets.symmetric(vertical: 16),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (mismatched)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                l10n.notificationRulesMismatchedDescription,
                style: textTheme.bodyMedium?.copyWith(color: colorScheme.error),
              ),
            ),
          RadioGroup<DefaultNotificationMode>(
            groupValue: mismatched ? null : _savedMode,
            onChanged: (mode) {
              if (mode != null) _select(mode);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final mode in _choices)
                  RadioListTile<DefaultNotificationMode>(
                    value: mode,
                    enabled: savingMode == null,
                    secondary: mode == savingMode
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : null,
                    title: Text(switch (mode) {
                      DefaultNotificationMode.allMessages =>
                        l10n.roomNotificationModeAllMessages,
                      _ => l10n.roomNotificationModeMentionsOnly,
                    }),
                  ),
              ],
            ),
          ),
          MotionReveal(
            pace: RevealPace.strip,
            child: switch (_error) {
              final error? => Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                child: Text(
                  error,
                  style: textTheme.bodyMedium?.copyWith(
                    color: colorScheme.error,
                  ),
                ),
              ),
              null => null,
            },
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
      ],
    );
  }
}
