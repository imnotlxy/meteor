import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/services/account_scope.dart';

/// Removing, banning or unbanning a member: each needs a confirmation that
/// names the member and what the action does to them.
enum MemberModerationAction { kick, ban, unban }

/// Asks to confirm [action] on [member] and applies it. Resolves to whether
/// it was applied; cancelling sends nothing.
Future<bool> showMemberModerationDialog(
  BuildContext context, {
  required String roomId,
  required RoomMember member,
  required MemberModerationAction action,
}) async {
  final applied = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) =>
        MemberModerationDialog(roomId: roomId, member: member, action: action),
  );
  return applied ?? false;
}

/// Lets the user pick a new role for [member] among the levels they may
/// grant, and applies it. Resolves to whether it was applied.
Future<bool> showChangeMemberRoleDialog(
  BuildContext context, {
  required String roomId,
  required RoomMember member,
  required int? maxGrantablePowerLevel,
  required int defaultPowerLevel,
  int? powerLevelsThreshold,
}) async {
  final applied = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) => ChangeMemberRoleDialog(
      roomId: roomId,
      member: member,
      maxGrantablePowerLevel: maxGrantablePowerLevel,
      defaultPowerLevel: defaultPowerLevel,
      powerLevelsThreshold: powerLevelsThreshold,
    ),
  );
  return applied ?? false;
}

/// Confirms a kick, ban or unban. While it is being applied the dialog stays
/// open and cannot be submitted again; a failure is explained in place with
/// the reason kept, so it can be retried.
class MemberModerationDialog extends StatefulWidget {
  final String roomId;
  final RoomMember member;
  final MemberModerationAction action;

  const MemberModerationDialog({
    super.key,
    required this.roomId,
    required this.member,
    required this.action,
  });

  @override
  State<MemberModerationDialog> createState() => _MemberModerationDialogState();
}

class _MemberModerationDialogState extends State<MemberModerationDialog>
    with AccountScoped {
  final TextEditingController _reasonController = TextEditingController();
  bool _isSubmitting = false;
  String? _error;

  bool get _isRevokingInvite =>
      widget.action == MemberModerationAction.kick &&
      widget.member.membership == RoomMemberMembership.invited;

  bool get _takesReason => widget.action != MemberModerationAction.unban;

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting) return;
    final l10n = context.l10n;
    final name = widget.member.displayName;
    final failedAction = switch (widget.action) {
      MemberModerationAction.kick when _isRevokingInvite =>
        l10n.membersRevokeInviteFailed(name),
      MemberModerationAction.kick => l10n.membersKickFailed(name),
      MemberModerationAction.ban => l10n.membersBanFailed(name),
      MemberModerationAction.unban => l10n.membersUnbanFailed(name),
    };
    setState(() {
      _isSubmitting = true;
      _error = null;
    });
    final roomId = widget.roomId;
    final userId = widget.member.userId;
    final reason = _reasonController.text;
    final error = await _attempt(switch (widget.action) {
      MemberModerationAction.kick => () => hub.kickRoomMember(
        roomId,
        userId,
        reason: reason,
      ),
      MemberModerationAction.ban => () => hub.banRoomMember(
        roomId,
        userId,
        reason: reason,
      ),
      MemberModerationAction.unban => () => hub.unbanRoomMember(roomId, userId),
    });
    if (!mounted) return;
    if (error == null || error.code == HubErrorCode.sessionEnded) {
      // A signed out session is already leaving for the login page.
      Navigator.of(context).pop(error == null);
      return;
    }
    setState(() {
      _isSubmitting = false;
      _error = _failureMessage(l10n, failedAction, error);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final name = widget.member.displayName;
    final error = _error;
    final (title, description, confirm) = switch (widget.action) {
      MemberModerationAction.kick when _isRevokingInvite => (
        l10n.membersRevokeInviteTitle(name),
        l10n.membersRevokeInviteDescription,
        l10n.membersRevokeInviteConfirm,
      ),
      MemberModerationAction.kick => (
        l10n.membersKickTitle(name),
        l10n.membersKickDescription,
        l10n.membersKickConfirm,
      ),
      MemberModerationAction.ban => (
        l10n.membersBanTitle(name),
        l10n.membersBanDescription,
        l10n.membersBan,
      ),
      MemberModerationAction.unban => (
        l10n.membersUnbanTitle(name),
        l10n.membersUnbanDescription,
        l10n.membersUnban,
      ),
    };

    return PopScope(
      canPop: !_isSubmitting,
      child: AlertDialog(
        title: Text(title),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MemberIdentity(roomId: widget.roomId, member: widget.member),
              const SizedBox(height: 16),
              Text(description),
              if (_takesReason) ...[
                const SizedBox(height: 16),
                FocusReturn(
                  busy: _isSubmitting,
                  child: TextField(
                    key: const ValueKey('member-moderation-reason'),
                    controller: _reasonController,
                    enabled: !_isSubmitting,
                    maxLines: 3,
                    minLines: 1,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => unawaited(_submit()),
                    decoration: InputDecoration(
                      labelText: l10n.membersReason,
                      helperText: l10n.membersReasonHelp,
                    ),
                  ),
                ),
              ],
              MotionReveal(
                pace: RevealPace.strip,
                child: error == null ? null : _DialogError(error),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _isSubmitting
                ? null
                : () => Navigator.of(context).pop(false),
            child: Text(l10n.cancel),
          ),
          _SubmitButton(
            label: error == null ? confirm : l10n.retry,
            isSubmitting: _isSubmitting,
            isDestructive: widget.action != MemberModerationAction.unban,
            onPressed: () => unawaited(_submit()),
          ),
        ],
      ),
    );
  }
}

/// A role the user can pick, by the power level it stands for; `null` level
/// means one typed in.
typedef _RoleOption = ({String label, int? level});

/// Picks a new power level for a member among the ones the user may grant,
/// spelling out the change and warning when it cannot be undone by the user.
/// A null [maxGrantablePowerLevel] means any level, as for a room creator.
class ChangeMemberRoleDialog extends StatefulWidget {
  final String roomId;
  final RoomMember member;
  final int? maxGrantablePowerLevel;
  final int defaultPowerLevel;

  /// The level needed to change roles, when known, so lowering one's own
  /// role below it can warn that this cannot be changed back.
  final int? powerLevelsThreshold;

  const ChangeMemberRoleDialog({
    super.key,
    required this.roomId,
    required this.member,
    required this.maxGrantablePowerLevel,
    required this.defaultPowerLevel,
    this.powerLevelsThreshold,
  });

  @override
  State<ChangeMemberRoleDialog> createState() => _ChangeMemberRoleDialogState();
}

class _ChangeMemberRoleDialogState extends State<ChangeMemberRoleDialog>
    with AccountScoped {
  static const _administratorLevel = 100;
  static const _moderatorLevel = 50;

  /// Matrix power levels are integers within JSON's safe range.
  static const _maxMatrixLevel = 9007199254740991;

  late final TextEditingController _customLevelController =
      TextEditingController(text: '$_currentLevel');
  late _RoleOption _selected;
  bool _isInitialized = false;
  bool _isSubmitting = false;
  String? _error;

  int get _currentLevel => widget.member.powerLevel ?? 0;

  List<_RoleOption> _options(AppLocalizations l10n) {
    final presets = <_RoleOption>[
      (label: l10n.memberRoleAdmin, level: _administratorLevel),
      (label: l10n.memberRoleModerator, level: _moderatorLevel),
      (label: l10n.memberRoleMember, level: widget.defaultPowerLevel),
    ];
    final seenLevels = <int>{};
    return [
      for (final preset in presets)
        if (_mayGrant(preset.level!) && seenLevels.add(preset.level!)) preset,
      (label: l10n.memberRoleCustom, level: null),
    ];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_isInitialized) return;
    _isInitialized = true;
    final options = _options(context.l10n);
    _selected = options.firstWhere(
      (option) => option.level == _currentLevel,
      orElse: () => options.last,
    );
  }

  /// The level the dialog would apply, `null` while the custom one is not a
  /// level the user may grant.
  int? get _newLevel {
    final preset = _selected.level;
    if (preset != null) return preset;
    final typed = int.tryParse(_customLevelController.text.trim());
    if (typed == null || typed.abs() > _maxMatrixLevel || !_mayGrant(typed)) {
      return null;
    }
    return typed;
  }

  bool _mayGrant(int level) {
    final max = widget.maxGrantablePowerLevel;
    return max == null || level <= max;
  }

  bool get _canSubmit {
    final newLevel = _newLevel;
    return !_isSubmitting && newLevel != null && newLevel != _currentLevel;
  }

  @override
  void dispose() {
    _customLevelController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final newLevel = _newLevel;
    if (!_canSubmit || newLevel == null) return;
    final l10n = context.l10n;
    final failedAction = l10n.membersRoleChangeFailed(
      widget.member.displayName,
    );
    setState(() {
      _isSubmitting = true;
      _error = null;
    });
    final error = await _attempt(
      () => hub.setRoomMemberPowerLevel(
        widget.roomId,
        widget.member.userId,
        newLevel,
      ),
    );
    if (!mounted) return;
    if (error == null || error.code == HubErrorCode.sessionEnded) {
      Navigator.of(context).pop(error == null);
      return;
    }
    setState(() {
      _isSubmitting = false;
      _error = _failureMessage(l10n, failedAction, error);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final member = widget.member;
    final options = _options(l10n);
    final newLevel = _newLevel;
    final error = _error;
    final isCustom = _selected.level == null;
    final customText = _customLevelController.text.trim();
    final maxLevel = widget.maxGrantablePowerLevel;

    return PopScope(
      canPop: !_isSubmitting,
      child: AlertDialog(
        title: Text(
          member.isCurrentUser
              ? l10n.membersChangeOwnRoleTitle
              : l10n.membersChangeRoleTitle(member.displayName),
        ),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MemberIdentity(roomId: widget.roomId, member: member),
              const SizedBox(height: 8),
              RadioGroup<_RoleOption>(
                groupValue: _selected,
                onChanged: (option) {
                  if (option == null || _isSubmitting) return;
                  setState(() => _selected = option);
                },
                child: Column(
                  children: [
                    for (final option in options)
                      RadioListTile<_RoleOption>(
                        value: option,
                        enabled: !_isSubmitting,
                        contentPadding: EdgeInsets.zero,
                        title: Text(option.label),
                        subtitle: option.level == null
                            ? null
                            : Text(l10n.membersPowerLevel(option.level!)),
                      ),
                  ],
                ),
              ),
              if (isCustom)
                FocusReturn(
                  busy: _isSubmitting,
                  child: TextField(
                    key: const ValueKey('member-role-custom-level'),
                    controller: _customLevelController,
                    enabled: !_isSubmitting,
                    autofocus: true,
                    keyboardType: const TextInputType.numberWithOptions(
                      signed: true,
                    ),
                    inputFormatters: [
                      FilteringTextInputFormatter.allow(RegExp(r'^-?\d*')),
                    ],
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      labelText: l10n.membersCustomLevel,
                      helperText: maxLevel == null
                          ? null
                          : l10n.membersCustomLevelHelp(maxLevel),
                      errorText: newLevel == null && customText.isNotEmpty
                          ? maxLevel == null
                                ? l10n.membersCustomLevelNotANumber
                                : l10n.membersCustomLevelInvalid(maxLevel)
                          : null,
                    ),
                  ),
                ),
              if (newLevel != null && newLevel != _currentLevel) ...[
                const SizedBox(height: 16),
                Text(
                  l10n.membersRoleChange(
                    _levelLabel(l10n, _currentLevel),
                    _levelLabel(l10n, newLevel),
                  ),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                if (member.isCurrentUser && newLevel < _currentLevel)
                  _DialogWarning(
                    _losesPowerLevels(newLevel)
                        ? '${l10n.membersDemoteSelfWarning} '
                              '${l10n.rolesLosePermissionsWarning}'
                        : l10n.membersDemoteSelfWarning,
                  )
                else if (!member.isCurrentUser && newLevel == maxLevel)
                  _DialogWarning(
                    l10n.membersPromoteToOwnLevelWarning(member.displayName),
                  ),
              ],
              MotionReveal(
                pace: RevealPace.strip,
                child: error == null ? null : _DialogError(error),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _isSubmitting
                ? null
                : () => Navigator.of(context).pop(false),
            child: Text(l10n.cancel),
          ),
          _SubmitButton(
            label: error == null ? l10n.membersChangeRole : l10n.retry,
            isSubmitting: _isSubmitting,
            isDestructive: member.isCurrentUser,
            onPressed: _canSubmit ? () => unawaited(_submit()) : null,
          ),
        ],
      ),
    );
  }

  bool _losesPowerLevels(int newLevel) {
    final threshold = widget.powerLevelsThreshold;
    return threshold != null &&
        newLevel < threshold &&
        _currentLevel >= threshold;
  }

  String _levelLabel(AppLocalizations l10n, int level) {
    final role = switch (level) {
      >= _administratorLevel => l10n.memberRoleAdmin,
      >= _moderatorLevel => l10n.memberRoleModerator,
      _ when level == widget.defaultPowerLevel => l10n.memberRoleMember,
      _ => l10n.memberRoleCustom,
    };
    return l10n.memberRoleWithLevel(role, level);
  }
}

/// Runs a moderation command, returning its failure instead of throwing.
Future<HubException?> _attempt(Future<void> Function() command) async {
  try {
    await command();
    return null;
  } on HubException catch (error) {
    return error;
  }
}

String _failureMessage(
  AppLocalizations l10n,
  String action,
  HubException error,
) {
  if (error.code == HubErrorCode.forbidden) {
    return l10n.membersActionForbidden(action);
  }
  return hubErrorMessage(l10n, action, error);
}

/// Who an action targets: avatar, name and Matrix ID, so that members with
/// the same display name cannot be mistaken for each other.
class MemberIdentity extends StatelessWidget {
  final String roomId;
  final RoomMember member;

  const MemberIdentity({super.key, required this.roomId, required this.member});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Avatar(
              roomId: roomId,
              name: member.displayName,
              avatarUrl: member.avatarUrl,
              radius: 20,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    member.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    member.userId,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SubmitButton extends StatelessWidget {
  final String label;
  final bool isSubmitting;
  final bool isDestructive;
  final VoidCallback? onPressed;

  const _SubmitButton({
    required this.label,
    required this.isSubmitting,
    required this.isDestructive,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return FilledButton(
      style: isDestructive
          ? FilledButton.styleFrom(
              backgroundColor: colorScheme.error,
              foregroundColor: colorScheme.onError,
            )
          : null,
      onPressed: isSubmitting ? null : onPressed,
      child: isSubmitting
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Text(context.l10n.membersApplying),
              ],
            )
          : Text(label),
    );
  }
}

class _DialogWarning extends StatelessWidget {
  final String message;

  const _DialogWarning(this.message);

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colorScheme.errorContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.warning_amber_rounded,
                size: 20,
                color: colorScheme.onErrorContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: colorScheme.onErrorContainer),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DialogError extends StatelessWidget {
  final String message;

  const _DialogError(this.message);

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, size: 20, color: colorScheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colorScheme.error),
            ),
          ),
        ],
      ),
    );
  }
}
