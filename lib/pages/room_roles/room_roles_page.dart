import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_power_levels.dart';
import 'package:meteor/pages/member_moderation_dialogs.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/settings_status.dart';

/// A room's admins and moderators, and the role each room action needs.
///
/// Roles change through the same path as on the member list. Thresholds are
/// offered as member, moderator or admin; a custom level is shown as it is
/// and kept until the user picks a role for it. Levels above the user's own
/// cannot be chosen, as the homeserver would refuse them, so only lowering
/// one's own role can lose the power to change permissions, and that is
/// confirmed first. Like the security page, a change applies at once,
/// shows the requested value while it is being saved, explains a failure
/// under its group, and the page reloads whenever sync changes the room.
class RoomRolesPage extends StatefulWidget {
  final String roomId;

  const RoomRolesPage({super.key, required this.roomId});

  @override
  State<RoomRolesPage> createState() => _RoomRolesPageState();
}

enum _Group {
  admins,
  moderators,
  messages([
    PowerLevelAction.sendMessages,
    PowerLevelAction.redactOthers,
    PowerLevelAction.pinMessages,
    PowerLevelAction.notifyRoom,
  ]),
  membership([
    PowerLevelAction.invite,
    PowerLevelAction.kick,
    PowerLevelAction.ban,
  ]),
  details([
    PowerLevelAction.changeName,
    PowerLevelAction.changeTopic,
    PowerLevelAction.changeAvatar,
  ]),
  settings([
    PowerLevelAction.changeJoinRule,
    PowerLevelAction.changeHistoryVisibility,
    PowerLevelAction.enableEncryption,
    PowerLevelAction.changePowerLevels,
    PowerLevelAction.changeOtherSettings,
  ]);

  final List<PowerLevelAction> actions;

  const _Group([this.actions = const []]);

  static _Group of(PowerLevelAction action) =>
      values.firstWhere((group) => group.actions.contains(action));
}

class _RoomRolesPageState extends State<RoomRolesPage> {
  RoomPowerLevelSettings? _settings;
  RoomMembers? _members;
  HubException? _loadError;
  HubException? _membersError;
  bool _isLoading = true;
  // Sync can start a reload while another is still running; only the latest
  // may show its result, or an older read could replace a newer one.
  int _latestRequest = 0;
  late final StreamSubscription<String> _stateChanges;

  final _errors = <_Group, String>{};
  final _pendingLevels = <PowerLevelAction, int>{};
  final _savingMembers = <String>{};

  @override
  void initState() {
    super.initState();
    _stateChanges = HubEvents.roomDetailsChanged
        .where((roomId) => roomId == widget.roomId)
        .listen((_) => unawaited(_load()));
    _load();
  }

  @override
  void dispose() {
    unawaited(_stateChanges.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    final request = ++_latestRequest;
    setState(() => _isLoading = true);
    final settings = _attempt(() => Hub.roomPowerLevelSettings(widget.roomId));
    final members = _attempt(() => Hub.roomMembers(widget.roomId));
    final (settingsResult, settingsError) = await settings;
    final (membersResult, membersError) = await members;
    if (!mounted || request != _latestRequest) return;
    setState(() {
      _isLoading = false;
      _loadError = settingsError;
      _membersError = membersError;
      _settings = settingsResult ?? _settings;
      _members = membersResult ?? _members;
    });
  }

  /// Runs [change], reloading after it succeeds and explaining under
  /// [group] why it failed.
  Future<void> _apply(
    _Group group,
    String failedAction,
    Future<void> Function() change,
  ) async {
    setState(() => _errors.remove(group));
    final (_, error) = await _attempt(() async {
      await change();
      return true;
    });
    if (!mounted) return;
    if (error == null) await _load();
    if (!mounted) return;
    setState(() {
      if (error != null && error.code != HubErrorCode.sessionEnded) {
        _errors[group] = hubErrorMessage(context.l10n, failedAction, error);
      }
    });
  }

  Future<void> _setThreshold(PowerLevelAction action, int level) async {
    if (_pendingLevels.containsKey(action)) return;
    setState(() => _pendingLevels[action] = level);
    final l10n = context.l10n;
    await _apply(
      _Group.of(action),
      l10n.rolesThresholdFailed(powerLevelActionLabel(l10n, action)),
      () => Hub.setRoomPowerLevelThreshold(widget.roomId, action, level),
    );
    if (mounted) setState(() => _pendingLevels.remove(action));
  }

  Future<void> _changeRole(
    RoomMembers members,
    RoomPowerLevelSettings settings,
    RoomMember member,
  ) async {
    final applied = await showChangeMemberRoleDialog(
      context,
      roomId: widget.roomId,
      member: member,
      maxGrantablePowerLevel: members.maxGrantablePowerLevel,
      defaultPowerLevel: members.defaultPowerLevel,
      powerLevelsThreshold: settings.levelOf(
        PowerLevelAction.changePowerLevels,
      ),
    );
    if (applied && mounted) unawaited(_load());
  }

  Future<void> _removeRole(
    _Group group,
    RoomMembers members,
    RoomPowerLevelSettings settings,
    RoomMember member,
  ) async {
    if (_savingMembers.contains(member.userId)) return;
    final newLevel = members.defaultPowerLevel;
    if (member.isCurrentUser) {
      final threshold = settings.levelOf(PowerLevelAction.changePowerLevels);
      final confirmed = await confirmRemoveOwnRole(
        context,
        losesPowerLevels: newLevel < threshold,
      );
      if (!confirmed || !mounted) return;
    }
    setState(() => _savingMembers.add(member.userId));
    await _apply(
      group,
      context.l10n.rolesRemoveRoleFailed(member.displayName),
      () => Hub.setRoomMemberPowerLevel(widget.roomId, member.userId, newLevel),
    );
    if (mounted) setState(() => _savingMembers.remove(member.userId));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: AppBar(title: Text(context.l10n.rolesTitle)),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    final l10n = context.l10n;
    final settings = _settings;
    if (settings == null) {
      if (_isLoading) return const Center(child: CircularProgressIndicator());
      return SettingsLoadFailure(
        message: switch (_loadError) {
          final error? => hubErrorMessage(l10n, l10n.rolesLoadFailed, error),
          null => l10n.rolesLoadFailed,
        },
        onRetry: _load,
      );
    }
    final members = _members;
    final membersError = switch (_membersError) {
      final error? when members == null => hubErrorMessage(
        l10n,
        l10n.rolesMembersLoadFailed,
        error,
      ),
      _ => null,
    };

    Widget roleGroup(_Group group, bool Function(RoomMember) holdsRole) {
      return _RoleGroup(
        title: group == _Group.admins
            ? l10n.rolesAdminsTitle
            : l10n.rolesModeratorsTitle,
        emptyText: group == _Group.admins
            ? l10n.rolesNoAdmins
            : l10n.rolesNoModerators,
        roomId: widget.roomId,
        members: members == null
            ? null
            : [
                for (final member in members.members)
                  if (_isInRoom(member) && holdsRole(member)) member,
              ],
        savingMembers: _savingMembers,
        error: _errors[group] ?? membersError,
        onChangeRole: members == null
            ? null
            : (member) => unawaited(_changeRole(members, settings, member)),
        onRemoveRole: members == null
            ? null
            : (member) =>
                  unawaited(_removeRole(group, members, settings, member)),
      );
    }

    return RefreshIndicator(
      onRefresh: _load,
      child: SettingsListView(
        children: [
          if (!settings.canChange) SettingsReadOnlyNotice(l10n.rolesReadOnly),
          roleGroup(
            _Group.admins,
            (member) =>
                member.role == RoomMemberRole.creator ||
                member.role == RoomMemberRole.administrator,
          ),
          roleGroup(
            _Group.moderators,
            (member) => member.role == RoomMemberRole.moderator,
          ),
          if (settings.canChange)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                child: Text(
                  l10n.rolesPermissionsHelp,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          for (final group in _Group.values)
            if (group.actions.isNotEmpty)
              SettingsGroup(
                title: _groupTitle(group),
                children: [
                  for (final threshold in settings.thresholds)
                    if (group.actions.contains(threshold.action))
                      PowerLevelThresholdTile(
                        threshold: threshold,
                        pendingLevel: _pendingLevels[threshold.action],
                        reaches: settings.reaches,
                        showsOwnRoleLimit: settings.canChange,
                        onChanged: threshold.canChange
                            ? (level) => unawaited(
                                _setThreshold(threshold.action, level),
                              )
                            : null,
                      ),
                  if (_errors[group] case final error?)
                    SettingsGroupError(error),
                ],
              ),
        ],
      ),
    );
  }

  String _groupTitle(_Group group) {
    final l10n = context.l10n;
    return switch (group) {
      _Group.admins => l10n.rolesAdminsTitle,
      _Group.moderators => l10n.rolesModeratorsTitle,
      _Group.messages => l10n.rolesMessagesTitle,
      _Group.membership => l10n.rolesMembershipTitle,
      _Group.details => l10n.rolesDetailsTitle,
      _Group.settings => l10n.rolesSettingsTitle,
    };
  }

  static bool _isInRoom(RoomMember member) =>
      member.membership == RoomMemberMembership.joined ||
      member.membership == RoomMemberMembership.invited;
}

Future<(T?, HubException?)> _attempt<T>(Future<T> Function() command) async {
  try {
    return (await command(), null);
  } on HubException catch (error) {
    return (null, error);
  }
}

String powerLevelActionLabel(AppLocalizations l10n, PowerLevelAction action) {
  return switch (action) {
    PowerLevelAction.sendMessages => l10n.rolesActionSendMessages,
    PowerLevelAction.redactOthers => l10n.rolesActionRedactOthers,
    PowerLevelAction.pinMessages => l10n.rolesActionPinMessages,
    PowerLevelAction.notifyRoom => l10n.rolesActionNotifyRoom,
    PowerLevelAction.invite => l10n.rolesActionInvite,
    PowerLevelAction.kick => l10n.rolesActionKick,
    PowerLevelAction.ban => l10n.rolesActionBan,
    PowerLevelAction.changeName => l10n.rolesActionChangeName,
    PowerLevelAction.changeTopic => l10n.rolesActionChangeTopic,
    PowerLevelAction.changeAvatar => l10n.rolesActionChangeAvatar,
    PowerLevelAction.changeJoinRule => l10n.rolesActionChangeJoinRule,
    PowerLevelAction.changeHistoryVisibility =>
      l10n.rolesActionChangeHistoryVisibility,
    PowerLevelAction.enableEncryption => l10n.rolesActionEnableEncryption,
    PowerLevelAction.changePowerLevels => l10n.rolesActionChangePowerLevels,
    PowerLevelAction.changeOtherSettings => l10n.rolesActionChangeOtherSettings,
  };
}

/// The role [level] stands for, or the custom level itself.
String powerLevelLabel(AppLocalizations l10n, int level) {
  return switch (PowerLevelRole.forLevel(level)) {
    PowerLevelRole.member => l10n.memberRoleMember,
    PowerLevelRole.moderator => l10n.memberRoleModerator,
    PowerLevelRole.administrator => l10n.memberRoleAdmin,
    null => l10n.rolesCustomLevel(level),
  };
}

/// Asks before the user removes their own role, which only someone above
/// them can give back. Resolves to whether they confirmed.
Future<bool> confirmRemoveOwnRole(
  BuildContext context, {
  required bool losesPowerLevels,
}) async {
  final l10n = context.l10n;
  final colorScheme = Theme.of(context).colorScheme;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      icon: Icon(Icons.warning_amber_rounded, color: colorScheme.error),
      title: Text(l10n.rolesRemoveOwnRoleTitle),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Text(
          losesPowerLevels
              ? '${l10n.rolesRemoveOwnRoleBody}\n\n'
                    '${l10n.rolesLosePermissionsWarning}'
              : l10n.rolesRemoveOwnRoleBody,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l10n.rolesRemoveOwnRoleConfirm),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

enum _MemberAction { changeRole, removeRole }

class _RoleGroup extends StatelessWidget {
  final String title;
  final String emptyText;
  final String roomId;

  /// `null` while the members could not be loaded.
  final List<RoomMember>? members;
  final Set<String> savingMembers;
  final String? error;
  final ValueChanged<RoomMember>? onChangeRole;
  final ValueChanged<RoomMember>? onRemoveRole;

  const _RoleGroup({
    required this.title,
    required this.emptyText,
    required this.roomId,
    required this.members,
    required this.savingMembers,
    required this.error,
    required this.onChangeRole,
    required this.onRemoveRole,
  });

  @override
  Widget build(BuildContext context) {
    final members = this.members;

    return SettingsGroup(
      title: title,
      children: [
        if (members != null)
          for (final member in members)
            _RoleMemberTile(
              roomId: roomId,
              member: member,
              isSaving: savingMembers.contains(member.userId),
              onChangeRole: onChangeRole,
              onRemoveRole: onRemoveRole,
            ),
        if (members != null && members.isEmpty)
          ListTile(
            leading: const Icon(Icons.person_off_outlined),
            title: Text(emptyText),
          ),
        if (error case final error?) SettingsGroupError(error),
      ],
    );
  }
}

class _RoleMemberTile extends StatelessWidget {
  final String roomId;
  final RoomMember member;
  final bool isSaving;
  final ValueChanged<RoomMember>? onChangeRole;
  final ValueChanged<RoomMember>? onRemoveRole;

  const _RoleMemberTile({
    required this.roomId,
    required this.member,
    required this.isSaving,
    required this.onChangeRole,
    required this.onRemoveRole,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final onChangeRole = this.onChangeRole;
    final onRemoveRole = this.onRemoveRole;
    final canChange = member.canChangePowerLevel && onChangeRole != null;
    final subtitle = [
      if (member.role == RoomMemberRole.creator) l10n.memberRoleCreator,
      if (member.isCurrentUser) l10n.rolesYou else member.userId,
    ].join(' · ');

    return ListTile(
      leading: Avatar(
        roomId: roomId,
        name: member.displayName,
        avatarUrl: member.avatarUrl,
        radius: 20,
      ),
      title: Text(member.displayName, maxLines: 1),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: isSaving
          ? const SettingsSavingIndicator()
          : !canChange
          ? null
          : PopupMenuButton<_MemberAction>(
              tooltip: l10n.rolesMemberActions(member.displayName),
              onSelected: (action) => switch (action) {
                _MemberAction.changeRole => onChangeRole(member),
                _MemberAction.removeRole => onRemoveRole?.call(member),
              },
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: _MemberAction.changeRole,
                  child: Text(l10n.membersChangeRole),
                ),
                if (onRemoveRole != null)
                  PopupMenuItem(
                    value: _MemberAction.removeRole,
                    child: Text(l10n.rolesRemoveRole),
                  ),
              ],
            ),
    );
  }
}

/// One action's required role. Choosing a role applies it; a custom level
/// stays listed as the current choice until another one is picked, and
/// roles above the user's own are shown but cannot be chosen.
class PowerLevelThresholdTile extends StatelessWidget {
  final PowerLevelThreshold threshold;

  /// The level being saved, shown in place of the current one.
  final int? pendingLevel;

  /// Whether the user's own level reaches a level.
  final bool Function(int level) reaches;

  /// Explains why a threshold the user may not change is read-only, for
  /// someone who may change the others.
  final bool showsOwnRoleLimit;

  /// `null` when the user may not change this threshold.
  final ValueChanged<int>? onChanged;

  const PowerLevelThresholdTile({
    super.key,
    required this.threshold,
    required this.pendingLevel,
    required this.reaches,
    required this.showsOwnRoleLimit,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final level = pendingLevel ?? threshold.level;
    final isSaving = pendingLevel != null;
    final onChanged = this.onChanged;
    final label = powerLevelActionLabel(l10n, threshold.action);
    final subtitle = onChanged == null && showsOwnRoleLimit
        ? '${powerLevelLabel(l10n, level)} · ${l10n.rolesAboveOwnRole}'
        : powerLevelLabel(l10n, level);

    final tile = ListTile(
      title: Text(label),
      subtitle: Text(subtitle),
      enabled: onChanged != null || !showsOwnRoleLimit,
      trailing: isSaving
          ? const SettingsSavingIndicator()
          : onChanged == null
          ? null
          : const Icon(Icons.arrow_drop_down),
    );
    if (onChanged == null) return tile;

    return PopupMenuButton<int>(
      // The row itself already names the permission.
      tooltip: '',
      enabled: !isSaving,
      initialValue: level,
      onSelected: (chosen) {
        if (chosen != level) onChanged(chosen);
      },
      itemBuilder: (context) => [
        for (final role in PowerLevelRole.values.reversed)
          CheckedPopupMenuItem(
            value: role.level,
            checked: role.level == level,
            enabled: reaches(role.level),
            child: Text(powerLevelLabel(l10n, role.level)),
          ),
        if (PowerLevelRole.forLevel(level) == null)
          CheckedPopupMenuItem(
            value: level,
            checked: true,
            child: Text(powerLevelLabel(l10n, level)),
          ),
      ],
      child: tile,
    );
  }
}
