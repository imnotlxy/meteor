import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/identity_warning.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/pages/invite_users_page.dart';
import 'package:meteor/pages/member_moderation_dialogs.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/search_clear_button.dart';
import 'package:meteor/widgets/user_presence.dart';

/// Shows the members of a Matrix room grouped by membership (active, banned,
/// left) along with their room-level roles, and offers moderators the
/// actions their power level allows on each member: removing, banning,
/// lifting bans and changing roles. In encrypted rooms it also shows how far
/// the user trusts each member's identity and lets them accept or verify a
/// changed one. The list follows sync, so changes made here or elsewhere show
/// up once the server has applied them.
class RoomMembersPage extends StatefulWidget {
  final String roomId;
  final String roomName;

  const RoomMembersPage({
    super.key,
    required this.roomId,
    required this.roomName,
  });

  @override
  State<RoomMembersPage> createState() => _RoomMembersPageState();
}

class _RoomMembersPageState extends State<RoomMembersPage> {
  final TextEditingController _searchController = TextEditingController();
  late final StreamSubscription<String> _stateChanges;
  late final StreamSubscription<UserIdentitiesChanged> _identityChanges;

  /// The outcome of the latest identity action on each member, shown on
  /// their card.
  final Map<String, _IdentityFeedback> _identityFeedback = {};
  final Set<String> _identityActionUserIds = {};
  RoomMembers _roomMembers = const RoomMembers(members: []);
  String _query = '';
  HubException? _error;
  bool _isLoading = true;
  int _latestRequest = 0;

  List<RoomMember> get _members => _roomMembers.members;

  @override
  void initState() {
    super.initState();
    _stateChanges = HubEvents.roomDetailsChanged
        .where((roomId) => roomId == widget.roomId)
        .listen((_) => unawaited(_requestMembers(showLoading: false)));
    // Verifying a member changes no warning, so the room's warnings alone
    // would miss it. Until the first list arrives, any change may concern
    // it.
    _identityChanges = HubEvents.userIdentitiesChanged
        .where(
          (changes) =>
              _members.isEmpty ||
              _members.any((member) => changes.concerns(member.userId)),
        )
        .listen((_) => unawaited(_requestMembers(showLoading: false)));
    _requestMembers();
  }

  @override
  void dispose() {
    unawaited(_stateChanges.cancel());
    unawaited(_identityChanges.cancel());
    _searchController.dispose();
    super.dispose();
  }

  List<RoomMember> get _filteredMembers {
    final normalizedQuery = _query.trim().toLowerCase();
    if (normalizedQuery.isEmpty) {
      return _members;
    }

    return _members
        .where((member) {
          return member.displayName.toLowerCase().contains(normalizedQuery) ||
              member.userId.toLowerCase().contains(normalizedQuery);
        })
        .toList(growable: false);
  }

  List<RoomMember> _membersWith(
    List<RoomMember> members,
    Set<RoomMemberMembership> memberships,
  ) {
    return members
        .where((member) => memberships.contains(member.membership))
        .toList(growable: false);
  }

  int get _activeCount => _membersWith(_members, const {
    RoomMemberMembership.joined,
    RoomMemberMembership.invited,
  }).length;

  int get _bannedCount =>
      _membersWith(_members, const {RoomMemberMembership.banned}).length;

  int get _joinedCount => _members
      .where((member) => member.membership == RoomMemberMembership.joined)
      .length;

  int get _invitedCount => _members
      .where((member) => member.membership == RoomMemberMembership.invited)
      .length;

  int get _moderatorCount => _members
      .where(
        (member) =>
            member.role == RoomMemberRole.creator ||
            member.role == RoomMemberRole.administrator ||
            member.role == RoomMemberRole.moderator,
      )
      .length;

  Future<void> _requestMembers({bool showLoading = true}) async {
    if (showLoading) {
      setState(() {
        _isLoading = true;
        _error = null;
      });
    }
    final request = ++_latestRequest;
    RoomMembers? roomMembers;
    HubException? error;
    try {
      roomMembers = await Hub.roomMembers(widget.roomId);
    } on HubException catch (exception) {
      error = exception;
    }
    // Refreshes overlap when sync reports changes in quick succession; an
    // earlier one finishing last must not bring back an older list.
    if (!mounted || request != _latestRequest) return;
    // A failed background refresh keeps showing the last known list.
    if (roomMembers == null && !_isLoading && _error == null) return;
    setState(() {
      _isLoading = false;
      _error = error;
      _roomMembers = roomMembers ?? const RoomMembers(members: []);
    });
  }

  Future<void> _openInviteUsers() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) =>
            InviteUsersPage(roomId: widget.roomId, roomName: widget.roomName),
      ),
    );
    if (mounted) {
      _requestMembers();
    }
  }

  void _onMemberAction(RoomMember member, _MemberAction action) {
    switch (action) {
      case _MemberAction.acceptIdentity || _MemberAction.verifyAgain:
        unawaited(_changeIdentityTrust(member, action));
      case _MemberAction.changeRole ||
          _MemberAction.kick ||
          _MemberAction.ban ||
          _MemberAction.unban:
        unawaited(_moderate(member, action));
    }
  }

  /// Verifying again only sends the request; the SAS dialog opens app-wide
  /// once the member accepts it, and the list follows when it succeeds.
  Future<void> _changeIdentityTrust(
    RoomMember member,
    _MemberAction action,
  ) async {
    final userId = member.userId;
    if (!_identityActionUserIds.add(userId)) return;
    setState(() => _identityFeedback.remove(userId));
    final isVerifying = action == _MemberAction.verifyAgain;
    HubException? failure;
    try {
      if (isVerifying) {
        await Hub.startUserVerification(userId);
      } else {
        await Hub.acknowledgeIdentityChange(userId);
      }
    } on HubException catch (error) {
      failure = error;
    }
    _identityActionUserIds.remove(userId);
    if (!mounted) return;
    final l10n = context.l10n;
    setState(() {
      if (failure != null) {
        _identityFeedback[userId] = _IdentityFeedback(
          hubErrorMessage(
            l10n,
            isVerifying
                ? l10n.userProfileVerificationRequestFailed
                : l10n.identityWarningAcknowledgeFailed,
            failure,
          ),
          isError: true,
        );
      } else if (isVerifying) {
        _identityFeedback[userId] = _IdentityFeedback(
          l10n.userProfileVerificationRequestSent,
          isError: false,
        );
      }
    });
    if (failure == null && !isVerifying) {
      await _requestMembers(showLoading: false);
    }
  }

  Future<void> _moderate(RoomMember member, _MemberAction action) async {
    final roomId = widget.roomId;
    final Future<bool> dialog;
    if (action == _MemberAction.changeRole) {
      if (!_roomMembers.canChangePowerLevels) return;
      dialog = showChangeMemberRoleDialog(
        context,
        roomId: roomId,
        member: member,
        maxGrantablePowerLevel: _roomMembers.maxGrantablePowerLevel,
        defaultPowerLevel: _roomMembers.defaultPowerLevel,
      );
    } else {
      dialog = showMemberModerationDialog(
        context,
        roomId: roomId,
        member: member,
        action: switch (action) {
          _MemberAction.kick => MemberModerationAction.kick,
          _MemberAction.ban => MemberModerationAction.ban,
          _ => MemberModerationAction.unban,
        },
      );
    }
    if (await dialog && mounted) {
      await _requestMembers(showLoading: false);
    }
  }

  void _onSearchChanged(String value) {
    setState(() {
      _query = value;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      appBar: AppBar(
        title: Text(l10n.membersTitle),
        actions: [
          IconButton(
            tooltip: l10n.membersInviteUsers,
            icon: const Icon(Icons.person_add_alt_1_outlined),
            onPressed: _openInviteUsers,
          ),
          IconButton(
            tooltip: l10n.membersRefresh,
            icon: const Icon(Icons.refresh),
            onPressed: _requestMembers,
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      return const _MembersLoadingState();
    }

    final error = _error;
    if (error != null) {
      return _RoomMembersErrorState(
        error: hubErrorMessage(
          context.l10n,
          context.l10n.membersLoadFailed,
          error,
        ),
        onRetry: _requestMembers,
      );
    }

    if (_members.isEmpty) {
      return const _EmptyMembersState();
    }

    final filteredMembers = _filteredMembers;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
          child: _MembersHero(
            roomName: widget.roomName,
            activeCount: _activeCount,
            joinedCount: _joinedCount,
            invitedCount: _invitedCount,
            bannedCount: _bannedCount,
            moderatorCount: _moderatorCount,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          child: _MemberSearchField(
            controller: _searchController,
            onChanged: _onSearchChanged,
          ),
        ),
        Expanded(
          child: filteredMembers.isEmpty
              ? _NoMemberSearchResultsState(query: _query)
              : _MemberList(
                  roomId: widget.roomId,
                  sections: _memberSections(filteredMembers),
                  identityFeedback: _identityFeedback,
                  onAction: _onMemberAction,
                ),
        ),
      ],
    );
  }

  List<_MemberSection> _memberSections(List<RoomMember> filteredMembers) {
    final isSearching = _query.trim().isNotEmpty;
    final l10n = context.l10n;
    return [
      _MemberSection(
        label: isSearching
            ? l10n.membersSearchResults
            : l10n.membersRoomMembers,
        countLabel: l10n.membersMemberCount,
        members: _membersWith(filteredMembers, const {
          RoomMemberMembership.joined,
          RoomMemberMembership.invited,
        }),
      ),
      _MemberSection(
        label: l10n.membersBanned,
        countLabel: l10n.membersUserCount,
        members: _membersWith(filteredMembers, const {
          RoomMemberMembership.banned,
        }),
      ),
      _MemberSection(
        label: l10n.membersLeft,
        countLabel: l10n.membersUserCount,
        members: _membersWith(filteredMembers, const {
          RoomMemberMembership.left,
        }),
      ),
    ].where((section) => section.members.isNotEmpty).toList(growable: false);
  }
}

class _MembersHero extends StatelessWidget {
  final String roomName;
  final int activeCount;
  final int joinedCount;
  final int invitedCount;
  final int bannedCount;
  final int moderatorCount;

  const _MembersHero({
    required this.roomName,
    required this.activeCount,
    required this.joinedCount,
    required this.invitedCount,
    required this.bannedCount,
    required this.moderatorCount,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(28),
        gradient: LinearGradient(
          begin: AlignmentDirectional.topStart,
          end: AlignmentDirectional.bottomEnd,
          colors: [
            colorScheme.primaryContainer,
            colorScheme.secondaryContainer.withValues(alpha: 0.78),
          ],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: colorScheme.surface.withValues(alpha: 0.68),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Icon(
                      Icons.groups_2_outlined,
                      color: colorScheme.primary,
                      size: 28,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        roomName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleLarge?.copyWith(
                          color: colorScheme.onPrimaryContainer,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        l10n.membersPeopleInRoom(activeCount),
                        style: textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onPrimaryContainer.withValues(
                            alpha: 0.76,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _HeroStatChip(
                  icon: Icons.check_circle_outline,
                  label: l10n.membersJoined,
                  value: joinedCount.toString(),
                ),
                if (invitedCount > 0)
                  _HeroStatChip(
                    icon: Icons.mail_outline,
                    label: l10n.membersInvited,
                    value: invitedCount.toString(),
                  ),
                if (moderatorCount > 0)
                  _HeroStatChip(
                    icon: Icons.shield_outlined,
                    label: l10n.membersStaff,
                    value: moderatorCount.toString(),
                  ),
                if (bannedCount > 0)
                  _HeroStatChip(
                    icon: Icons.block,
                    label: l10n.membersBanned,
                    value: bannedCount.toString(),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _HeroStatChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;

  const _HeroStatChip({
    required this.icon,
    required this.label,
    required this.value,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: colorScheme.onPrimaryContainer.withValues(alpha: 0.08),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: colorScheme.primary),
            const SizedBox(width: 6),
            Text(
              value,
              style: TextStyle(
                color: colorScheme.onSurface,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 4),
            Text(label, style: TextStyle(color: colorScheme.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }
}

class _MemberSearchField extends StatelessWidget {
  final TextEditingController controller;
  final ValueChanged<String> onChanged;

  const _MemberSearchField({required this.controller, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return SearchBar(
      controller: controller,
      onChanged: onChanged,
      hintText: context.l10n.membersSearchHint,
      leading: const Icon(Icons.search),
      trailing: [
        SearchClearButton(
          controller: controller,
          tooltip: context.l10n.clearSearch,
          onCleared: () => onChanged(''),
        ),
      ],
    );
  }
}

class _MembersSectionHeader extends StatelessWidget {
  final String label;
  final String countLabel;

  const _MembersSectionHeader({required this.label, required this.countLabel});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Row(
      children: [
        Text(
          label,
          style: Theme.of(context).textTheme.titleSmall
              ?.copyWith(fontWeight: FontWeight.w700),
        ),
        const Spacer(),
        Text(
          countLabel,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

/// A titled group of members sharing the same kind of membership.
class _MemberSection {
  final String label;
  final String Function(int count) countLabel;
  final List<RoomMember> members;

  const _MemberSection({
    required this.label,
    required this.countLabel,
    required this.members,
  });
}

/// A message about an identity action on one member, shown on their card.
class _IdentityFeedback {
  final String message;
  final bool isError;

  const _IdentityFeedback(this.message, {required this.isError});
}

class _MemberList extends StatelessWidget {
  final String roomId;
  final List<_MemberSection> sections;
  final Map<String, _IdentityFeedback> identityFeedback;
  final void Function(RoomMember member, _MemberAction action) onAction;

  const _MemberList({
    required this.roomId,
    required this.sections,
    required this.identityFeedback,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      slivers: [
        for (final (index, section) in sections.indexed) ...[
          SliverPadding(
            padding: EdgeInsets.fromLTRB(16, index == 0 ? 0 : 14, 16, 10),
            sliver: SliverToBoxAdapter(
              child: _MembersSectionHeader(
                label: section.label,
                countLabel: section.countLabel(section.members.length),
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverList.separated(
              itemCount: section.members.length,
              separatorBuilder: (context, index) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final member = section.members[index];
                return _MemberCard(
                  roomId: roomId,
                  member: member,
                  identityFeedback: identityFeedback[member.userId],
                  onAction: (action) => onAction(member, action),
                );
              },
            ),
          ),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 24)),
      ],
    );
  }
}

class _MemberCard extends StatelessWidget {
  final String roomId;
  final RoomMember member;
  final _IdentityFeedback? identityFeedback;
  final ValueChanged<_MemberAction> onAction;

  const _MemberCard({
    required this.roomId,
    required this.member,
    required this.identityFeedback,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Avatar(
              roomId: roomId,
              name: member.displayName,
              avatarUrl: member.avatarUrl,
              presenceUserId: member.membership == RoomMemberMembership.joined
                  ? member.userId
                  : null,
              radius: 24,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: _MemberDetails(
                member: member,
                identityFeedback: identityFeedback,
              ),
            ),
            if (_actionsFor(member).isNotEmpty) ...[
              const SizedBox(width: 4),
              _MemberActionsButton(
                key: ValueKey('member-actions-${member.userId}'),
                roomId: roomId,
                member: member,
                onAction: onAction,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

enum _MemberAction { verifyAgain, acceptIdentity, changeRole, kick, ban, unban }

/// The actions [member] is open to, in the order offered: resolving a changed
/// identity first, then moderation.
List<_MemberAction> _actionsFor(RoomMember member) => [
  if (member.verification == UserVerificationStatus.verificationViolation)
    _MemberAction.verifyAgain,
  if (member.verification.isChanged) _MemberAction.acceptIdentity,
  if (member.canChangePowerLevel) _MemberAction.changeRole,
  if (member.canKick) _MemberAction.kick,
  if (member.canBan) _MemberAction.ban,
  if (member.canUnban) _MemberAction.unban,
];

/// Opens a member's actions: a menu on desktop, a bottom sheet
/// that also names the member on touch devices.
class _MemberActionsButton extends StatelessWidget {
  final String roomId;
  final RoomMember member;
  final ValueChanged<_MemberAction> onAction;

  const _MemberActionsButton({
    super.key,
    required this.roomId,
    required this.member,
    required this.onAction,
  });

  Future<void> _open(BuildContext context, MenuController menu) async {
    if (isDesktopPlatform(Theme.of(context).platform)) {
      menu.isOpen ? menu.close() : menu.open();
      return;
    }
    final action = await showModalBottomSheet<_MemberAction>(
      context: context,
      showDragHandle: true,
      builder: (context) => _MemberActionsSheet(roomId: roomId, member: member),
    );
    if (action != null) onAction(action);
  }

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      menuChildren: [
        for (final action in _actionsFor(member))
          _MemberActionMenuItem(
            member: member,
            action: action,
            onPressed: () => onAction(action),
          ),
      ],
      builder: (context, menu, child) => IconButton(
        tooltip: context.l10n.membersActions,
        icon: const Icon(Icons.more_vert),
        onPressed: () => unawaited(_open(context, menu)),
      ),
    );
  }
}

(IconData, String) _actionPresentation(
  AppLocalizations l10n,
  RoomMember member,
  _MemberAction action,
) {
  return switch (action) {
    _MemberAction.verifyAgain => (
      Icons.verified_user_outlined,
      l10n.identityWarningVerifyAgain,
    ),
    _MemberAction.acceptIdentity => (
      Icons.how_to_reg_outlined,
      l10n.memberIdentityAccept,
    ),
    _MemberAction.changeRole => (
      Icons.admin_panel_settings_outlined,
      l10n.membersChangeRole,
    ),
    _MemberAction.kick when member.membership == RoomMemberMembership.invited =>
      (Icons.cancel_schedule_send_outlined, l10n.membersRevokeInvite),
    _MemberAction.kick => (Icons.person_remove_outlined, l10n.membersKick),
    _MemberAction.ban => (Icons.block, l10n.membersBan),
    _MemberAction.unban => (Icons.lock_open_outlined, l10n.membersUnban),
  };
}

bool _isDestructive(_MemberAction action) =>
    action == _MemberAction.kick || action == _MemberAction.ban;

class _MemberActionMenuItem extends StatelessWidget {
  final RoomMember member;
  final _MemberAction action;
  final VoidCallback onPressed;

  const _MemberActionMenuItem({
    required this.member,
    required this.action,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final (icon, label) = _actionPresentation(context.l10n, member, action);
    final color = _isDestructive(action) ? colorScheme.error : null;

    return MenuItemButton(
      leadingIcon: Icon(icon, color: color),
      onPressed: onPressed,
      child: Text(label, style: TextStyle(color: color)),
    );
  }
}

class _MemberActionsSheet extends StatelessWidget {
  final String roomId;
  final RoomMember member;

  const _MemberActionsSheet({required this.roomId, required this.member});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: MemberIdentity(roomId: roomId, member: member),
            ),
            for (final action in _actionsFor(member))
              Builder(
                builder: (context) {
                  final (icon, label) = _actionPresentation(
                    l10n,
                    member,
                    action,
                  );
                  final color = _isDestructive(action)
                      ? colorScheme.error
                      : null;
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                    leading: Icon(icon, color: color),
                    title: Text(label, style: TextStyle(color: color)),
                    onTap: () => Navigator.of(context).pop(action),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}

class _MemberDetails extends StatelessWidget {
  final RoomMember member;
  final _IdentityFeedback? identityFeedback;

  const _MemberDetails({required this.member, this.identityFeedback});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                member.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            if (member.isCurrentUser)
              _MemberBadge(label: context.l10n.memberBadgeYou),
          ],
        ),
        const SizedBox(height: 3),
        Text(
          member.userId,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
        if (member.membership == RoomMemberMembership.joined)
          _MemberPresence(userId: member.userId),
        const SizedBox(height: 9),
        _MemberBadges(member: member),
        if (identityFeedback case final feedback?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: feedback.isError
                ? InlineError(feedback.message)
                : Text(
                    feedback.message,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
          ),
      ],
    );
  }
}

class _MemberPresence extends StatelessWidget {
  final String userId;

  const _MemberPresence({required this.userId});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return UserPresenceBuilder(
      userId: userId,
      builder: (context, presence) {
        if (!presence.isKnown) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.only(top: 3),
          child: PresenceStatusText(
            presence: presence,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        );
      },
    );
  }
}

class _MemberBadges extends StatelessWidget {
  final RoomMember member;

  const _MemberBadges({required this.member});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final badges = <Widget>[
      switch (member.membership) {
        RoomMemberMembership.joined => _MemberBadge(
          label: l10n.membersJoined,
          icon: Icons.check_circle_outline,
          tone: _BadgeTone.neutral,
        ),
        RoomMemberMembership.invited => _MemberBadge(
          label: l10n.membersInvited,
          icon: Icons.mail_outline,
          tone: _BadgeTone.secondary,
        ),
        RoomMemberMembership.banned => _MemberBadge(
          label: l10n.membersBanned,
          icon: Icons.block,
          tone: _BadgeTone.error,
        ),
        RoomMemberMembership.left => _MemberBadge(
          label: l10n.membersLeft,
          icon: Icons.logout,
          tone: _BadgeTone.neutral,
        ),
      },
      if (member.role != RoomMemberRole.user)
        _MemberBadge(
          label: _roleLabel(l10n, member.role),
          icon: Icons.shield_outlined,
          tone: _BadgeTone.tertiary,
        ),
      ?_identityBadge(l10n, member.verification),
    ];

    return Wrap(spacing: 6, runSpacing: 6, children: badges);
  }

  _MemberBadge? _identityBadge(
    AppLocalizations l10n,
    UserVerificationStatus verification,
  ) {
    return switch (verification) {
      UserVerificationStatus.verified => _MemberBadge(
        label: l10n.memberIdentityVerified,
        icon: Icons.verified_outlined,
      ),
      UserVerificationStatus.verificationViolation => _MemberBadge(
        label: l10n.memberIdentityChanged,
        icon: Icons.gpp_maybe_outlined,
        tone: _BadgeTone.error,
      ),
      UserVerificationStatus.pinViolation => _MemberBadge(
        label: l10n.memberIdentityChanged,
        icon: Icons.published_with_changes,
        tone: _BadgeTone.secondary,
      ),
      UserVerificationStatus.unknown ||
      UserVerificationStatus.unverified ||
      UserVerificationStatus.noIdentity => null,
    };
  }

  String _roleLabel(AppLocalizations l10n, RoomMemberRole role) {
    return switch (role) {
      RoomMemberRole.creator => l10n.memberRoleCreator,
      RoomMemberRole.administrator => l10n.memberRoleAdmin,
      RoomMemberRole.moderator => l10n.memberRoleModerator,
      RoomMemberRole.user => l10n.memberRoleMember,
    };
  }
}

enum _BadgeTone { primary, secondary, tertiary, neutral, error }

class _MemberBadge extends StatelessWidget {
  final String label;
  final IconData? icon;
  final _BadgeTone tone;

  const _MemberBadge({
    required this.label,
    this.icon,
    this.tone = _BadgeTone.primary,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final colors = _BadgeColors.from(colorScheme, tone);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 13, color: colors.foreground),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: colors.foreground,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BadgeColors {
  final Color background;
  final Color foreground;

  const _BadgeColors({required this.background, required this.foreground});

  factory _BadgeColors.from(ColorScheme colorScheme, _BadgeTone tone) {
    return switch (tone) {
      _BadgeTone.primary => _BadgeColors(
        background: colorScheme.primaryContainer,
        foreground: colorScheme.onPrimaryContainer,
      ),
      _BadgeTone.secondary => _BadgeColors(
        background: colorScheme.secondaryContainer,
        foreground: colorScheme.onSecondaryContainer,
      ),
      _BadgeTone.tertiary => _BadgeColors(
        background: colorScheme.tertiaryContainer,
        foreground: colorScheme.onTertiaryContainer,
      ),
      _BadgeTone.neutral => _BadgeColors(
        background: colorScheme.surface,
        foreground: colorScheme.onSurfaceVariant,
      ),
      _BadgeTone.error => _BadgeColors(
        background: colorScheme.errorContainer,
        foreground: colorScheme.onErrorContainer,
      ),
    };
  }
}

class _MembersLoadingState extends StatelessWidget {
  const _MembersLoadingState();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(
            context.l10n.membersLoading,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _RoomMembersErrorState extends StatelessWidget {
  final String error;
  final VoidCallback onRetry;

  const _RoomMembersErrorState({required this.error, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.errorContainer.withValues(alpha: 0.38),
            borderRadius: BorderRadius.circular(28),
          ),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _StateIcon(
                  icon: Icons.group_off_outlined,
                  backgroundColor: colorScheme.errorContainer,
                  foregroundColor: colorScheme.onErrorContainer,
                ),
                const SizedBox(height: 18),
                Text(
                  error,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
                const SizedBox(height: 18),
                FilledButton.icon(
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh),
                  label: Text(context.l10n.retry),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyMembersState extends StatelessWidget {
  const _EmptyMembersState();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _StateIcon(
              icon: Icons.groups_2_outlined,
              backgroundColor: colorScheme.secondaryContainer,
              foregroundColor: colorScheme.onSecondaryContainer,
            ),
            const SizedBox(height: 16),
            Text(
              context.l10n.membersEmptyTitle,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              context.l10n.membersEmptyDescription,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _NoMemberSearchResultsState extends StatelessWidget {
  final String query;

  const _NoMemberSearchResultsState({required this.query});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _StateIcon(
              icon: Icons.person_search_outlined,
              backgroundColor: colorScheme.surfaceContainerHighest,
              foregroundColor: colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Text(
              context.l10n.membersNoMatches(query),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              context.l10n.membersNoMatchesHint,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _StateIcon extends StatelessWidget {
  final IconData icon;
  final Color backgroundColor;
  final Color foregroundColor;

  const _StateIcon({
    required this.icon,
    required this.backgroundColor,
    required this.foregroundColor,
  });

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(color: backgroundColor, shape: BoxShape.circle),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Icon(icon, size: 34, color: foregroundColor),
      ),
    );
  }
}
