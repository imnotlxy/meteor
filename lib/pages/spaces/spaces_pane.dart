import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/spaces/new_space_page.dart';
import 'package:meteor/pages/spaces/space_room_list_view.dart';
import 'package:meteor/pages/spaces/spaces_pane_header.dart';
import 'package:meteor/widgets/add_menu_button.dart';
import 'package:meteor/widgets/fab_clearance.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/decline_invite_dialog.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/status_view.dart';

/// The Spaces destination of the room list page, modelled on Element X's
/// Spaces tab: the joined top-level spaces and pending space invites, from
/// which spaces and their subspaces are opened in place, and where spaces are
/// created or joined.
///
/// The opened spaces form a stack inside this pane instead of routes, so the
/// two-pane layout keeps the hierarchy on the left while chats open on the
/// right. System back pops that stack while the pane is [isActive].
class SpacesPane extends StatefulWidget {
  final List<RoomSummary> spaceInvites;
  final String? selectedRoomId;
  final bool isActive;
  final bool isTwoPane;

  /// Whether spaces are added from a button in the header, as beside a
  /// navigation rail, rather than from a floating one.
  final bool addsFromHeader;
  final ValueChanged<SpaceRoom> onOpenRoom;
  final VoidCallback onOpenSettings;

  const SpacesPane({
    super.key,
    required this.spaceInvites,
    required this.isActive,
    required this.isTwoPane,
    required this.addsFromHeader,
    required this.onOpenRoom,
    required this.onOpenSettings,
    this.selectedRoomId,
  });

  @override
  State<SpacesPane> createState() => SpacesPaneState();
}

class SpacesPaneState extends State<SpacesPane> {
  late final StreamSubscription<List<SpaceRoom>> _spaceListSubscription;
  List<SpaceRoom>? _spaces;
  final List<SpaceRoom> _openSpaces = <SpaceRoom>[];
  final Set<String> _pendingInviteIds = <String>{};
  final GlobalKey<AddMenuButtonState> _addSpaceButtonKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _spaceListSubscription = HubEvents.spaceList.listen(_applySpaces);
    unawaited(_loadSpaces());
  }

  @override
  void dispose() {
    _spaceListSubscription.cancel();
    super.dispose();
  }

  Future<void> _loadSpaces() async {
    try {
      _applySpaces(await Hub.spaceList());
    } on HubException {
      // Every room list refresh pushes `space_list` again.
    }
  }

  void _applySpaces(List<SpaceRoom> spaces) {
    if (mounted) {
      setState(() => _spaces = spaces);
    }
  }

  void _openSpace(SpaceRoom space) {
    setState(() => _openSpaces.add(space));
  }

  /// Shows [space] as the only open space, e.g. right after creating or
  /// joining it. Sync may not have delivered it yet, so the caller passes
  /// what it already knows.
  void showSpace(SpaceRoom space) {
    setState(() {
      _openSpaces
        ..clear()
        ..add(space);
    });
  }

  void _showAddSpaceMenu() {
    final button = _addSpaceButtonKey.currentState;
    if (button == null) {
      unawaited(_showAddSpaceSheet());
    } else {
      button.open();
    }
  }

  Future<void> _showAddSpaceSheet() async {
    final action = await showModalBottomSheet<_AddSpaceAction>(
      context: context,
      showDragHandle: true,
      builder: (context) => const _AddSpaceSheet(),
    );
    if (!mounted || action == null) {
      return;
    }
    await _addSpace(action);
  }

  Future<void> _addSpace(_AddSpaceAction action) async {
    switch (action) {
      case _AddSpaceAction.create:
        await _openSpaceFrom(const NewSpacePage());
      case _AddSpaceAction.join:
        await _openSpaceFrom(DiscoverPage(spacesOnly: true));
    }
  }

  Future<void> _openSpaceFrom(Widget page) async {
    final space = await Navigator.of(context)
        .push<SpaceRoom>(MaterialPageRoute(builder: (context) => page));
    if (mounted && space != null) {
      showSpace(space);
    }
  }

  void _closeSpace() {
    if (_openSpaces.isNotEmpty) {
      setState(_openSpaces.removeLast);
    }
  }

  void _closeSpacesFrom(int depth) {
    setState(() => _openSpaces.removeRange(depth, _openSpaces.length));
  }

  Future<void> _declineAndBlockInvite(RoomSummary invite) async {
    final choice = await showDeclineInviteDialog(context, invite);
    if (!mounted || choice == null) return;
    if (!await _respondToInvite(invite, accept: false) || !mounted) return;
    await applyDeclineInviteChoice(context, roomId: invite.id, choice: choice);
  }

  /// Returns whether the response went through.
  Future<bool> _respondToInvite(
    RoomSummary invite, {
    required bool accept,
  }) async {
    if (_pendingInviteIds.contains(invite.id)) {
      return false;
    }
    setState(() => _pendingInviteIds.add(invite.id));
    try {
      if (accept) {
        await Hub.acceptRoomInvite(invite.id);
      } else {
        await Hub.rejectRoomInvite(invite.id);
      }
      return true;
    } on HubException catch (exception) {
      if (mounted) {
        showHubErrorSnackBar(
          context,
          accept
              ? context.l10n.roomListAcceptInviteFailed
              : context.l10n.roomListRejectInviteFailed,
          exception,
          kind: ErrorVisibility.essential,
        );
      }
      return false;
    } finally {
      if (mounted) {
        setState(() => _pendingInviteIds.remove(invite.id));
      }
    }
  }

  Widget _buildAddSpaceButton() {
    final l10n = context.l10n;

    return AddMenuButton(
      key: _addSpaceButtonKey,
      icon: Icons.add,
      tooltip: l10n.spacesAddTooltip,
      dimension: 40,
      entries: [
        AddMenuEntry(
          icon: Icons.add_circle_outline,
          title: l10n.spacesCreate,
          subtitle: l10n.spacesCreateSubtitle,
          onSelected: () => unawaited(_addSpace(_AddSpaceAction.create)),
        ),
        AddMenuEntry(
          icon: Icons.travel_explore,
          title: l10n.spacesJoin,
          subtitle: l10n.spacesJoinSubtitle,
          onSelected: () => unawaited(_addSpace(_AddSpaceAction.join)),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final depth = _openSpaces.length;

    return PopScope(
      canPop: !widget.isActive || _openSpaces.isEmpty,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          _closeSpace();
        }
      },
      child: AnimatedSwitcher(
        duration: Motion.of(context).short4,
        switchInCurve: Motion.enter,
        switchOutCurve: Motion.exit,
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0.04, 0),
              end: Offset.zero,
            ).animate(animation),
            child: child,
          ),
        ),
        child: depth == 0
            ? _SpaceListView(
                key: const ValueKey('spaces'),
                spaces: _spaces,
                invites: widget.spaceInvites,
                pendingInviteIds: _pendingInviteIds,
                isTwoPane: widget.isTwoPane,
                addButton: widget.addsFromHeader
                    ? _buildAddSpaceButton()
                    : null,
                onOpenSpace: _openSpace,
                onOpenSettings: widget.onOpenSettings,
                onAddSpace: _showAddSpaceMenu,
                onAcceptInvite: (invite) =>
                    _respondToInvite(invite, accept: true),
                onDeclineInvite: (invite) =>
                    _respondToInvite(invite, accept: false),
                onDeclineAndBlockInvite: _declineAndBlockInvite,
              )
            : SpaceRoomListView(
                key: ValueKey('$depth:${_openSpaces.last.roomId}'),
                space: _openSpaces.last,
                selectedRoomId: widget.selectedRoomId,
                isTwoPane: widget.isTwoPane,
                onBack: _closeSpace,
                onOpenSpace: _openSpace,
                onOpenRoom: widget.onOpenRoom,
                onLeftSpace: () => _closeSpacesFrom(depth - 1),
              ),
      ),
    );
  }
}

class _SpaceListView extends StatelessWidget {
  final List<SpaceRoom>? spaces;
  final List<RoomSummary> invites;
  final Set<String> pendingInviteIds;
  final bool isTwoPane;

  /// Adds spaces from the header; without it a floating button does.
  final Widget? addButton;
  final ValueChanged<SpaceRoom> onOpenSpace;
  final VoidCallback onOpenSettings;
  final VoidCallback onAddSpace;
  final ValueChanged<RoomSummary> onAcceptInvite;
  final ValueChanged<RoomSummary> onDeclineInvite;
  final ValueChanged<RoomSummary> onDeclineAndBlockInvite;

  const _SpaceListView({
    super.key,
    required this.spaces,
    required this.invites,
    required this.pendingInviteIds,
    required this.isTwoPane,
    required this.addButton,
    required this.onOpenSpace,
    required this.onOpenSettings,
    required this.onAddSpace,
    required this.onAcceptInvite,
    required this.onDeclineInvite,
    required this.onDeclineAndBlockInvite,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final addButton = this.addButton;

    return Stack(
      children: [
        Column(
          children: [
            if (isTwoPane) const SizedBox(height: 8),
            SpacesPaneHeader(
              title: l10n.roomListSpaces,
              actions: [
                IconButton(
                  tooltip: l10n.spacesSettingsTooltip,
                  icon: const Icon(Icons.settings),
                  onPressed: onOpenSettings,
                ),
                if (addButton != null)
                  // Ends where the button beside the room search does.
                  Padding(
                    padding: const EdgeInsetsDirectional.only(
                      start: 4,
                      end: 12,
                    ),
                    child: addButton,
                  ),
              ],
            ),
            Expanded(
              child: LoadingTransition(child: _buildBody(context, l10n)),
            ),
          ],
        ),
        if (addButton == null)
          PositionedDirectional(
            end: kFloatingActionButtonMargin,
            bottom: floatingFabBottomOffset(context),
            child: FloatingActionButton.extended(
              heroTag: null,
              onPressed: onAddSpace,
              icon: const Icon(Icons.add),
              label: Text(l10n.spacesAddTooltip),
            ),
          ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, AppLocalizations l10n) {
    final spaces = this.spaces;
    if (spaces == null) {
      return const DelayedProgressIndicator();
    }
    if (spaces.isEmpty && invites.isEmpty) {
      return _NoSpacesState(onAddSpace: onAddSpace);
    }

    return ListView(
      padding: addButton == null
          ? EdgeInsets.only(bottom: extendedFabClearance(context))
          : null,
      children: [
        if (invites.isNotEmpty) ...[
          _SectionLabel(l10n.spacesInvites),
          for (final invite in invites)
            _SpaceInviteTile(
              key: ValueKey(invite.id),
              invite: invite,
              isPending: pendingInviteIds.contains(invite.id),
              onTap: () => onOpenSpace(_invitedSpace(invite)),
              onAccept: () => onAcceptInvite(invite),
              onDecline: () => onDeclineInvite(invite),
              onDeclineAndBlock: () => onDeclineAndBlockInvite(invite),
            ),
          if (spaces.isNotEmpty) _SectionLabel(l10n.spacesYourSpaces),
        ],
        for (final space in spaces)
          _SpaceTile(
            key: ValueKey(space.roomId),
            space: space,
            onTap: () => onOpenSpace(space),
          ),
      ],
    );
  }

  SpaceRoom _invitedSpace(RoomSummary invite) {
    return SpaceRoom(
      roomId: invite.id,
      name: invite.name,
      avatarUrl: invite.avatarUrl,
      isSpace: true,
      joinedMembersCount: invite.activeMembersCount,
      membership: SpaceRoomMembership.invited,
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;

  const _SectionLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
      child: Text(
        text,
        style: Theme.of(context).textTheme.titleSmall
            ?.copyWith(color: Theme.of(context).colorScheme.primary),
      ),
    );
  }
}

class _SpaceTile extends StatelessWidget {
  final SpaceRoom space;
  final VoidCallback onTap;

  const _SpaceTile({super.key, required this.space, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final topic = space.topic;
    final l10n = context.l10n;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Avatar(
                  name: space.name,
                  avatarUrl: space.avatarUrl,
                  roomId: space.roomId,
                  isSpace: true,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        space.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          space.childrenLabel(l10n),
                          space.membersLabel(l10n),
                        ].join(l10n.spaceFactSeparator),
                        style: textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                      if (topic != null)
                        Text(
                          topic,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right, color: colorScheme.onSurfaceVariant),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SpaceInviteTile extends StatelessWidget {
  final RoomSummary invite;
  final bool isPending;
  final VoidCallback onTap;
  final VoidCallback onAccept;
  final VoidCallback onDecline;
  final VoidCallback onDeclineAndBlock;

  const _SpaceInviteTile({
    super.key,
    required this.invite,
    required this.isPending,
    required this.onTap,
    required this.onAccept,
    required this.onDecline,
    required this.onDeclineAndBlock,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Avatar(
                  name: invite.name,
                  avatarUrl: invite.avatarUrl,
                  roomId: invite.id,
                  isSpace: true,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        invite.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        context.l10n.spacesInvitedYou,
                        style: textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          FilledButton.tonal(
                            onPressed: isPending ? null : onAccept,
                            child: Text(context.l10n.spaceRoomAcceptInvite),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: isPending ? null : onDecline,
                            child: Text(context.l10n.spaceDeclineInvite),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            onPressed: isPending ? null : onDeclineAndBlock,
                            tooltip: context.l10n.roomTileDeclineAndBlock,
                            color: colorScheme.error,
                            icon: const Icon(Icons.block),
                          ),
                          if (isPending) ...[
                            const SizedBox(width: 12),
                            const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NoSpacesState extends StatelessWidget {
  final VoidCallback onAddSpace;

  const _NoSpacesState({required this.onAddSpace});

  @override
  Widget build(BuildContext context) {
    return StatusView(
      icon: Icons.workspaces_outline,
      title: context.l10n.spacesEmptyTitle,
      message: context.l10n.spacesEmptyMessage,
      action: FilledButton.tonalIcon(
        onPressed: onAddSpace,
        icon: const Icon(Icons.add),
        label: Text(context.l10n.spacesAddTooltip),
      ),
    );
  }
}

enum _AddSpaceAction { create, join }

class _AddSpaceSheet extends StatelessWidget {
  const _AddSpaceSheet();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  l10n.spacesAddTooltip,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.add_circle_outline),
              title: Text(l10n.spacesCreate),
              subtitle: Text(l10n.spacesCreateSubtitle),
              onTap: () => Navigator.of(context).pop(_AddSpaceAction.create),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.travel_explore),
              title: Text(l10n.spacesJoin),
              subtitle: Text(l10n.spacesJoinSubtitle),
              onTap: () => Navigator.of(context).pop(_AddSpaceAction.join),
            ),
          ],
        ),
      ),
    );
  }
}
