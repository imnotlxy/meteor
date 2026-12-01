import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/room_members_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/services/account_scope.dart';

enum SpaceInfoAction { leave }

/// Bottom sheet with a space's details and actions, like the space settings
/// screen of Element X. Resolves to the action the user picked.
Future<SpaceInfoAction?> showSpaceInfoSheet(
  BuildContext context,
  SpaceRoom space,
) {
  return showModalBottomSheet<SpaceInfoAction>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => _SpaceInfoSheet(space: space),
  );
}

class _SpaceInfoSheet extends StatelessWidget {
  final SpaceRoom space;

  const _SpaceInfoSheet({required this.space});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final alias = space.canonicalAlias;
    final topic = space.topic;
    final l10n = context.l10n;

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Avatar(
              name: space.name,
              avatarUrl: space.avatarUrl,
              roomId: space.isKnownRoom ? space.roomId : null,
              radius: 40,
              isSpace: true,
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                space.name,
                textAlign: TextAlign.center,
                style: textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (alias != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: SelectableText(
                  alias,
                  style: textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                _FactChip(
                  icon: Icons.group_outlined,
                  label: space.membersLabel(l10n),
                ),
                _FactChip(icon: Icons.tag, label: space.childrenLabel(l10n)),
                _FactChip(
                  icon: joinRuleIcon(space.joinRule),
                  label: joinRuleLabel(space.joinRule, l10n),
                ),
              ],
            ),
            if (topic != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
                child: SelectableText(
                  topic,
                  textAlign: TextAlign.center,
                  style: textTheme.bodyLarge,
                ),
              ),
            const SizedBox(height: 16),
            if (space.isJoined) ...[
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                leading: const Icon(Icons.group_outlined),
                title: Text(l10n.spaceMembers),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.of(context).pop();
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => RoomMembersPage(
                        roomId: space.roomId,
                        roomName: space.name,
                      ),
                    ),
                  );
                },
              ),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                leading: Icon(Icons.logout, color: colorScheme.error),
                title: Text(
                  l10n.spaceLeave,
                  style: TextStyle(color: colorScheme.error),
                ),
                onTap: () => Navigator.of(context).pop(SpaceInfoAction.leave),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FactChip extends StatelessWidget {
  final IconData icon;
  final String label;

  const _FactChip({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Chip(
      avatar: Icon(icon, size: 18),
      label: Text(label),
      visualDensity: VisualDensity.compact,
    );
  }
}

String joinRuleLabel(SpaceJoinRule joinRule, AppLocalizations l10n) {
  return switch (joinRule) {
    SpaceJoinRule.public => l10n.spaceJoinRulePublic,
    SpaceJoinRule.invite || SpaceJoinRule.private => l10n.spaceJoinRuleInvite,
    SpaceJoinRule.knock => l10n.spaceJoinRuleKnock,
    SpaceJoinRule.restricted => l10n.spaceJoinRuleRestricted,
    SpaceJoinRule.knockRestricted => l10n.spaceJoinRuleKnockRestricted,
    SpaceJoinRule.unknown => l10n.spaceJoinRuleUnknown,
  };
}

/// Describes the kind of space by its join rule, e.g. "Public space".
String spaceKindLabel(SpaceJoinRule joinRule, AppLocalizations l10n) {
  return switch (joinRule) {
    SpaceJoinRule.public => l10n.spaceKindPublic,
    SpaceJoinRule.invite || SpaceJoinRule.private => l10n.spaceKindInvite,
    SpaceJoinRule.knock => l10n.spaceKindKnock,
    SpaceJoinRule.restricted => l10n.spaceKindRestricted,
    SpaceJoinRule.knockRestricted => l10n.spaceKindKnockRestricted,
    SpaceJoinRule.unknown => l10n.spaceKindUnknown,
  };
}

IconData joinRuleIcon(SpaceJoinRule joinRule) {
  return switch (joinRule) {
    SpaceJoinRule.public => Icons.public,
    SpaceJoinRule.restricted ||
    SpaceJoinRule.knockRestricted => Icons.workspaces_outline,
    _ => Icons.lock_outline,
  };
}

/// Confirms leaving [space] and lets the user pick which of its joined rooms
/// to leave too, mirroring Element X's leave-space screen. Rooms the user is
/// the last administrator of are kept. Resolves to true once the space was
/// left.
Future<bool> showLeaveSpaceDialog(BuildContext context, SpaceRoom space) async {
  final left = await showDialog<bool>(
    context: context,
    builder: (context) => _LeaveSpaceDialog(space: space),
  );
  return left ?? false;
}

class _LeaveSpaceDialog extends StatefulWidget {
  final SpaceRoom space;

  const _LeaveSpaceDialog({required this.space});

  @override
  State<_LeaveSpaceDialog> createState() => _LeaveSpaceDialogState();
}

class _LeaveSpaceDialogState extends State<_LeaveSpaceDialog>
    with AccountScoped {
  List<LeaveSpaceRoom>? _childRooms;
  bool _isLastSpaceOwner = false;
  final Set<String> _selectedRoomIds = <String>{};
  String? _error;
  bool _isLeaving = false;

  @override
  void initState() {
    super.initState();
    _loadPreview();
  }

  Future<void> _loadPreview() async {
    try {
      final rooms = await hub.leaveSpacePreview(widget.space.roomId);
      if (!mounted) {
        return;
      }
      final childRooms = rooms
          .where((entry) => entry.room.roomId != widget.space.roomId)
          .toList(growable: false);
      setState(() {
        _isLastSpaceOwner = rooms.any(
          (entry) =>
              entry.room.roomId == widget.space.roomId && entry.isLastOwner,
        );
        _childRooms = childRooms;
        _selectedRoomIds.addAll(
          childRooms
              .where((entry) => !entry.isLastOwner)
              .map((entry) => entry.room.roomId),
        );
      });
    } on HubException catch (exception) {
      if (mounted && !exception.isSessionEnd) {
        setState(
          () => _error = hubErrorMessage(
            context.l10n,
            context.l10n.spaceLeavePreviewFailed,
            exception,
          ),
        );
      }
    }
  }

  Future<void> _leave() async {
    setState(() {
      _isLeaving = true;
      _error = null;
    });
    try {
      await hub.leaveSpace(widget.space.roomId, _selectedRoomIds.toList());
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } on HubException catch (exception) {
      if (mounted && !exception.isSessionEnd) {
        setState(() {
          _isLeaving = false;
          _error = hubErrorMessage(
            context.l10n,
            context.l10n.spaceLeaveFailed,
            exception,
          );
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final childRooms = _childRooms;
    final error = _error;
    final l10n = context.l10n;

    return AlertDialog(
      title: Text(l10n.spaceLeaveTitle(widget.space.name)),
      content: SizedBox(
        width: 420,
        child: LoadingTransition(
          isLoading: childRooms == null && error == null,
          child: childRooms == null && error == null
              ? const SizedBox(height: 96, child: DelayedProgressIndicator())
              : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_isLastSpaceOwner)
                        _LeaveWarning(text: l10n.spaceLeaveLastAdminWarning),
                      if (childRooms != null && childRooms.isNotEmpty)
                        _LeaveRoomSelection(
                          rooms: childRooms,
                          selectedRoomIds: _selectedRoomIds,
                          enabled: !_isLeaving,
                          onChanged: (roomId, selected) => setState(() {
                            if (selected) {
                              _selectedRoomIds.add(roomId);
                            } else {
                              _selectedRoomIds.remove(roomId);
                            }
                          }),
                          onSelectAll: (selectAll) => setState(() {
                            _selectedRoomIds.clear();
                            if (selectAll) {
                              _selectedRoomIds.addAll(
                                childRooms
                                    .where((entry) => !entry.isLastOwner)
                                    .map((entry) => entry.room.roomId),
                              );
                            }
                          }),
                        )
                      else if (childRooms != null)
                        Text(l10n.spaceLeaveNoRoomsMessage),
                      MotionReveal(
                        pace: RevealPace.strip,
                        child: error == null
                            ? null
                            : Padding(
                                padding: const EdgeInsets.only(top: 12),
                                child: Text(
                                  error,
                                  style: TextStyle(color: colorScheme.error),
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isLeaving ? null : () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          onPressed: childRooms == null || _isLeaving ? null : _leave,
          child: _isLeaving
              ? SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: colorScheme.onSurfaceVariant,
                  ),
                )
              : Text(l10n.spaceLeaveWithRooms(_selectedRoomIds.length)),
        ),
      ],
    );
  }
}

class _LeaveWarning extends StatelessWidget {
  final String text;

  const _LeaveWarning({required this.text});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(
            Icons.warning_amber_rounded,
            color: colorScheme.onErrorContainer,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: colorScheme.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }
}

class _LeaveRoomSelection extends StatelessWidget {
  final List<LeaveSpaceRoom> rooms;
  final Set<String> selectedRoomIds;
  final bool enabled;
  final void Function(String roomId, bool selected) onChanged;
  final ValueChanged<bool> onSelectAll;

  const _LeaveRoomSelection({
    required this.rooms,
    required this.selectedRoomIds,
    required this.enabled,
    required this.onChanged,
    required this.onSelectAll,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final selectableCount = rooms.where((entry) => !entry.isLastOwner).length;
    final allSelected =
        selectableCount > 0 && selectedRoomIds.length == selectableCount;
    final l10n = context.l10n;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(l10n.spaceLeaveAlsoLeaveRooms)),
            if (selectableCount > 0)
              TextButton(
                onPressed: enabled ? () => onSelectAll(!allSelected) : null,
                child: Text(
                  allSelected ? l10n.spaceDeselectAll : l10n.spaceSelectAll,
                ),
              ),
          ],
        ),
        for (final entry in rooms)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.trailing,
            value: selectedRoomIds.contains(entry.room.roomId),
            onChanged: enabled && !entry.isLastOwner
                ? (selected) => onChanged(entry.room.roomId, selected ?? false)
                : null,
            secondary: Avatar(
              name: entry.room.name,
              avatarUrl: entry.room.avatarUrl,
              roomId: entry.room.roomId,
              radius: 18,
              isSpace: entry.room.isSpace,
            ),
            title: Text(
              entry.room.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: entry.isLastOwner
                ? Text(
                    l10n.spaceLastAdmin,
                    style: TextStyle(color: colorScheme.error),
                  )
                : null,
          ),
      ],
    );
  }
}
