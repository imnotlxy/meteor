import 'dart:async';

import 'package:flutter/material.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/pages/invite_users_page.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:meteor/widgets/avatar.dart';

/// Shows active members in a Matrix room and their room-level roles.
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
  late final StreamSubscription _membersSubscription;
  List<RoomMember> _members = const [];
  String _query = '';
  String? _error;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _membersSubscription = RoomMembersResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || response.roomId != widget.roomId) {
        return;
      }

      setState(() {
        _isLoading = false;
        _error = response.success
            ? null
            : response.error ?? 'Failed to load room members';
        _members = response.success ? response.toUiModels() : const [];
      });
    });
    _requestMembers();
  }

  @override
  void dispose() {
    _membersSubscription.cancel();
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

  void _requestMembers() {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    RequestRoomMembers(roomId: widget.roomId).sendSignalToRust();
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

  void _onSearchChanged(String value) {
    setState(() {
      _query = value;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      appBar: AppBar(
        title: const Text('Members'),
        backgroundColor: colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        actions: [
          IconButton(
            tooltip: 'Invite users',
            icon: const Icon(Icons.person_add_alt_1_outlined),
            onPressed: _openInviteUsers,
          ),
          IconButton(
            tooltip: 'Refresh members',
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
      return _RoomMembersErrorState(error: error, onRetry: _requestMembers);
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
            totalCount: _members.length,
            joinedCount: _joinedCount,
            invitedCount: _invitedCount,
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
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: _MembersSectionHeader(
            label: _query.trim().isEmpty ? 'Room members' : 'Search results',
            countLabel: _memberCountText(filteredMembers.length),
          ),
        ),
        Expanded(
          child: filteredMembers.isEmpty
              ? _NoMemberSearchResultsState(query: _query)
              : _MemberList(roomId: widget.roomId, members: filteredMembers),
        ),
      ],
    );
  }

  String _memberCountText(int visibleCount) {
    final totalCount = _members.length;
    if (_query.trim().isEmpty) {
      return _pluralize(totalCount, 'member');
    }

    return '$visibleCount of ${_pluralize(totalCount, 'member')}';
  }

  String _pluralize(int count, String label) {
    return count == 1 ? '1 $label' : '$count ${label}s';
  }
}

class _MembersHero extends StatelessWidget {
  final String roomName;
  final int totalCount;
  final int joinedCount;
  final int invitedCount;
  final int moderatorCount;

  const _MembersHero({
    required this.roomName,
    required this.totalCount,
    required this.joinedCount,
    required this.invitedCount,
    required this.moderatorCount,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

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
        boxShadow: [
          BoxShadow(
            color: colorScheme.shadow.withValues(alpha: 0.08),
            blurRadius: 20,
            offset: const Offset(0, 10),
          ),
        ],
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
                        '$totalCount people in this room',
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
                  label: 'Joined',
                  value: joinedCount.toString(),
                ),
                if (invitedCount > 0)
                  _HeroStatChip(
                    icon: Icons.mail_outline,
                    label: 'Invited',
                    value: invitedCount.toString(),
                  ),
                if (moderatorCount > 0)
                  _HeroStatChip(
                    icon: Icons.shield_outlined,
                    label: 'Staff',
                    value: moderatorCount.toString(),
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
    final colorScheme = Theme.of(context).colorScheme;

    return TextField(
      controller: controller,
      onChanged: onChanged,
      decoration: InputDecoration(
        hintText: 'Search by name or Matrix ID',
        prefixIcon: const Icon(Icons.search),
        filled: true,
        fillColor: colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: colorScheme.primary, width: 1.6),
        ),
        contentPadding: const EdgeInsets.symmetric(vertical: 14),
      ),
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
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        ),
        const Spacer(),
        Text(
          countLabel,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _MemberList extends StatelessWidget {
  final String roomId;
  final List<RoomMember> members;

  const _MemberList({required this.roomId, required this.members});

  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      itemCount: members.length,
      separatorBuilder: (context, index) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        return _MemberCard(roomId: roomId, member: members[index]);
      },
    );
  }
}

class _MemberCard extends StatelessWidget {
  final String roomId;
  final RoomMember member;

  const _MemberCard({required this.roomId, required this.member});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.34),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Avatar(
              roomId: roomId,
              name: member.displayName,
              avatarUrl: member.avatarUrl,
              radius: 24,
            ),
            const SizedBox(width: 14),
            Expanded(child: _MemberDetails(member: member)),
          ],
        ),
      ),
    );
  }
}

class _MemberDetails extends StatelessWidget {
  final RoomMember member;

  const _MemberDetails({required this.member});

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
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            if (member.isCurrentUser) const _MemberBadge(label: 'You'),
          ],
        ),
        const SizedBox(height: 3),
        Text(
          member.userId,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 9),
        _MemberBadges(member: member),
      ],
    );
  }
}

class _MemberBadges extends StatelessWidget {
  final RoomMember member;

  const _MemberBadges({required this.member});

  @override
  Widget build(BuildContext context) {
    final badges = <Widget>[
      _MemberBadge(
        label: member.membership == RoomMemberMembership.invited
            ? 'Invited'
            : 'Joined',
        icon: member.membership == RoomMemberMembership.invited
            ? Icons.mail_outline
            : Icons.check_circle_outline,
        tone: member.membership == RoomMemberMembership.invited
            ? _BadgeTone.secondary
            : _BadgeTone.neutral,
      ),
      if (member.role != RoomMemberRole.user)
        _MemberBadge(
          label: _roleLabel(member.role),
          icon: Icons.shield_outlined,
          tone: _BadgeTone.tertiary,
        ),
    ];

    return Wrap(spacing: 6, runSpacing: 6, children: badges);
  }

  String _roleLabel(RoomMemberRole role) {
    return switch (role) {
      RoomMemberRole.creator => 'Creator',
      RoomMemberRole.administrator => 'Admin',
      RoomMemberRole.moderator => 'Moderator',
      RoomMemberRole.user => 'Member',
    };
  }
}

enum _BadgeTone { primary, secondary, tertiary, neutral }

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
            'Loading members…',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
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
                  label: const Text('Try again'),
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
              'No members found.',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              'This room has no active members to display yet.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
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
              'No matches for "$query"',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              'Try searching by display name or Matrix ID.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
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
