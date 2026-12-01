import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/pages/spaces/add_space_rooms_page.dart';
import 'package:meteor/pages/spaces/space_info_sheet.dart';
import 'package:meteor/pages/spaces/space_room_tile.dart';
import 'package:meteor/pages/spaces/spaces_pane_header.dart';
import 'package:meteor/widgets/fab_clearance.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/add_menu_button.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/services/account_scope.dart';

/// The rooms and subspaces of one space, loaded page by page from the
/// server's `/hierarchy` (Element X's space screen).
class SpaceRoomListView extends StatefulWidget {
  /// What is already known about the space, shown until the hierarchy loads.
  final SpaceRoom space;
  final String? selectedRoomId;
  final VoidCallback onBack;
  final ValueChanged<SpaceRoom> onOpenSpace;
  final ValueChanged<SpaceRoom> onOpenRoom;
  final VoidCallback onLeftSpace;

  /// Adds the gap that lines the header up with the detail pane.
  final bool isTwoPane;

  /// Adds rooms from a button in the header, where the layout has a
  /// navigation rail; without it a floating button does.
  final bool addsFromHeader;

  const SpaceRoomListView({
    super.key,
    required this.space,
    required this.onBack,
    required this.onOpenSpace,
    required this.onOpenRoom,
    required this.onLeftSpace,
    this.selectedRoomId,
    this.isTwoPane = false,
    this.addsFromHeader = false,
  });

  @override
  State<SpaceRoomListView> createState() => _SpaceRoomListViewState();
}

class _SpaceRoomListViewState extends State<SpaceRoomListView>
    with AccountScoped {
  late final StreamSubscription<SpaceRoomListSnapshot> _subscription;
  SpaceRoomListSnapshot? _snapshot;
  HubException? _error;
  bool _isPaginating = false;
  bool _isDeclinePending = false;
  final Set<String> _pendingJoinRoomIds = <String>{};

  /// Memberships gained here, shown until the hierarchy entry catches up: an
  /// entry takes its membership from the store, which may lag the server (or,
  /// for knocks, never hear of it on some servers).
  final Map<String, SpaceRoomMembership> _membershipOverrides = {};

  final _scrollController = ScrollController();
  final _heroCardKey = GlobalKey();
  final _heroNameKey = GlobalKey();
  final GlobalKey<AddMenuButtonState> _addRoomsButtonKey = GlobalKey();

  /// The header names the space only once the header card, which already
  /// shows its name, has scrolled away, so the name never shows twice.
  final _isHeroNameScrolledAway = ValueNotifier(false);
  double? _heroNameEnd;

  String get _spaceId => widget.space.roomId;

  SpaceRoom get _space =>
      _withMembershipOverride(_snapshot?.space ?? widget.space);

  SpaceRoom _withMembershipOverride(SpaceRoom room) {
    final membership = _membershipOverrides[room.roomId];
    final isStale =
        room.membership == SpaceRoomMembership.none ||
        room.membership == SpaceRoomMembership.left ||
        room.membership == SpaceRoomMembership.invited;
    return membership == null || !isStale
        ? room
        : room.withMembership(membership);
  }

  @override
  void initState() {
    super.initState();
    _subscription = hubEvents.spaceRoomList
        .where((snapshot) => snapshot.spaceId == _spaceId)
        .listen(_applySnapshot);
    _scrollController.addListener(_updateHeroNameVisibility);
    unawaited(_open());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _isHeroNameScrolledAway.dispose();
    _subscription.cancel();
    unawaited(hub.closeSpaceRoomList(_spaceId).catchError((_) {}));
    super.dispose();
  }

  void _updateHeroNameVisibility() {
    final heroName = _heroNameKey.currentContext?.findRenderObject();
    final heroCard = _heroCardKey.currentContext?.findRenderObject();
    // The card leads the list, so where its name ends within the card is
    // also how far the list must scroll to hide it. The scroll offset is
    // already updated when this runs, but the layout is not, and the list
    // may have dropped the card, so the last known end stands in.
    if (heroName is RenderBox && heroCard is RenderBox && heroName.hasSize) {
      _heroNameEnd = heroName
          .localToGlobal(Offset(0, heroName.size.height), ancestor: heroCard)
          .dy;
    }
    final heroNameEnd = _heroNameEnd;
    _isHeroNameScrolledAway.value =
        heroNameEnd != null && _scrollController.offset >= heroNameEnd;
  }

  Future<void> _open() async {
    try {
      _applySnapshot(await hub.openSpaceRoomList(_spaceId));
    } on HubException catch (exception) {
      if (mounted && !exception.isSessionEnd) {
        setState(() => _error = exception);
      }
    }
  }

  void _applySnapshot(SpaceRoomListSnapshot snapshot) {
    if (!mounted) {
      return;
    }
    setState(() => _snapshot = snapshot);
  }

  Future<void> _paginate() async {
    if (_isPaginating) {
      return;
    }
    _isPaginating = true;
    try {
      await hub.paginateSpaceRoomList(_spaceId);
    } on HubException catch (exception) {
      if (mounted && !exception.isSessionEnd) {
        setState(() => _error = exception);
      }
    } finally {
      _isPaginating = false;
    }
  }

  Future<void> _reload() async {
    setState(() => _error = null);
    try {
      await hub.reloadSpaceRoomList(_spaceId);
    } on HubException catch (exception) {
      if (mounted && !exception.isSessionEnd) {
        setState(() => _error = exception);
      }
    }
  }

  void _retry() {
    setState(() => _error = null);
    if (_snapshot == null) {
      unawaited(_open());
    } else {
      unawaited(_paginate());
    }
  }

  Future<void> _join(SpaceRoom room) async {
    if (_pendingJoinRoomIds.contains(room.roomId)) {
      return;
    }
    setState(() => _pendingJoinRoomIds.add(room.roomId));
    try {
      final outcome = room.membership == SpaceRoomMembership.invited
          ? await hub
                .acceptRoomInvite(room.roomId)
                .then((_) => JoinSpaceRoomOutcome.joined)
          : await hub.joinSpaceRoom(room);
      if (!mounted) {
        return;
      }
      setState(() {
        _membershipOverrides[room.roomId] = switch (outcome) {
          JoinSpaceRoomOutcome.joined => SpaceRoomMembership.joined,
          JoinSpaceRoomOutcome.knocked => SpaceRoomMembership.knocked,
        };
      });
      switch (outcome) {
        case JoinSpaceRoomOutcome.joined when room.roomId == _spaceId:
          await _reload();
        case JoinSpaceRoomOutcome.joined:
          _openJoinedRoom(room);
        case JoinSpaceRoomOutcome.knocked:
          _showMessage(context.l10n.spaceAskedToJoin(room.name));
      }
    } on HubException catch (exception) {
      if (mounted && exception.code != HubErrorCode.sessionEnded) {
        showHubErrorSnackBar(
          context,
          context.l10n.spaceJoinRoomFailed(room.name),
          exception,
          kind: ErrorVisibility.essential,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _pendingJoinRoomIds.remove(room.roomId));
      }
    }
  }

  void _openJoinedRoom(SpaceRoom room) {
    if (mounted && !room.isSpace) {
      widget.onOpenRoom(room);
    }
  }

  Future<void> _declineSpaceInvite() async {
    setState(() => _isDeclinePending = true);
    try {
      await hub.rejectRoomInvite(_spaceId);
      widget.onLeftSpace();
    } on HubException catch (exception) {
      if (mounted) {
        showHubErrorSnackBar(
          context,
          context.l10n.roomListRejectInviteFailed,
          exception,
          kind: ErrorVisibility.essential,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isDeclinePending = false);
      }
    }
  }

  Future<void> _showInfo() async {
    final space = _space;
    final action = await showSpaceInfoSheet(context, space);
    if (!mounted || action != SpaceInfoAction.leave) {
      return;
    }
    final left = await showLeaveSpaceDialog(context, space);
    if (!mounted || !left) {
      return;
    }
    _showMessage(context.l10n.spaceLeft(space.name));
    widget.onLeftSpace();
  }

  bool get _canAddRooms =>
      _space.isJoined && (_snapshot?.canManageChildren ?? false);

  void _showAddRoomsMenu() {
    final button = _addRoomsButtonKey.currentState;
    if (button == null) {
      unawaited(_showAddRoomsSheet());
    } else {
      button.open();
    }
  }

  Future<void> _showAddRoomsSheet() async {
    final action = await showModalBottomSheet<_AddToSpaceAction>(
      context: context,
      showDragHandle: true,
      builder: (context) => _AddToSpaceSheet(spaceName: _space.name),
    );
    if (!mounted || action == null) {
      return;
    }
    await _addToSpace(action);
  }

  Future<void> _addToSpace(_AddToSpaceAction action) async {
    switch (action) {
      case _AddToSpaceAction.existingRooms:
        await Navigator.of(context).push<bool>(
          MaterialPageRoute(
            builder: (context) => AddSpaceRoomsPage(
              space: _space,
              existingChildIds: {
                for (final room in _snapshot?.rooms ?? const <SpaceRoom>[])
                  room.roomId,
              },
            ),
          ),
        );
      case _AddToSpaceAction.newRoom:
        final roomId = await Navigator.of(context).push<String>(
          MaterialPageRoute(
            builder: (context) => NewRoomPage(parentSpace: _space),
          ),
        );
        // Opened by id: when linking it to the space failed, the room is
        // not among the space's children.
        if (roomId != null) {
          _openJoinedRoom(
            SpaceRoom(
              roomId: roomId,
              name: roomId,
              membership: SpaceRoomMembership.joined,
            ),
          );
        }
    }
  }

  Widget _buildAddRoomsButton() {
    final l10n = context.l10n;

    return AddMenuButton(
      key: _addRoomsButtonKey,
      icon: Icons.add,
      tooltip: l10n.spaceAddRoomsTooltip,
      dimension: 40,
      entries: [
        AddMenuEntry(
          icon: Icons.playlist_add,
          title: l10n.spaceAddExistingRooms,
          subtitle: l10n.spaceAddExistingRoomsSubtitle,
          onSelected: () =>
              unawaited(_addToSpace(_AddToSpaceAction.existingRooms)),
        ),
        AddMenuEntry(
          icon: Icons.group_add_outlined,
          title: l10n.spaceCreateRoomInSpace,
          subtitle: l10n.spaceCreateRoomInSpaceSubtitle,
          onSelected: () => unawaited(_addToSpace(_AddToSpaceAction.newRoom)),
        ),
      ],
    );
  }

  void _showMessage(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void Function()? _tapHandler(SpaceRoom room) {
    if (room.isSpace) {
      return () => widget.onOpenSpace(room);
    }
    if (room.isJoined) {
      return () => widget.onOpenRoom(room);
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final space = _space;
    final addsFromHeader = widget.addsFromHeader && _canAddRooms;
    final addsFromFloatingButton = !widget.addsFromHeader && _canAddRooms;

    return Stack(
      children: [
        Column(
          children: [
            if (widget.isTwoPane) const SizedBox(height: 8),
            ValueListenableBuilder(
              valueListenable: _isHeroNameScrolledAway,
              builder: (context, isHeroNameScrolledAway, _) => SpacesPaneHeader(
                title: space.name,
                showsTitle: isHeroNameScrolledAway,
                onBack: widget.onBack,
                actions: [
                  IconButton(
                    tooltip: context.l10n.spaceInfo,
                    icon: const Icon(Icons.info_outline),
                    onPressed: _showInfo,
                  ),
                ],
                addButton: addsFromHeader ? _buildAddRoomsButton() : null,
              ),
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: _reload,
                child: _buildList(space),
              ),
            ),
          ],
        ),
        if (addsFromFloatingButton)
          PositionedDirectional(
            end: kFloatingActionButtonMargin,
            bottom: floatingFabBottomOffset(context),
            child: FloatingActionButton.extended(
              heroTag: null,
              onPressed: _showAddRoomsMenu,
              icon: const Icon(Icons.add),
              label: Text(context.l10n.spaceAddRoomsTooltip),
            ),
          ),
      ],
    );
  }

  Widget _buildList(SpaceRoom space) {
    final snapshot = _snapshot;
    final rooms = snapshot?.rooms ?? const <SpaceRoom>[];
    final hasMore = snapshot != null && !snapshot.endReached;

    return ListView.builder(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.only(
        bottom: !widget.addsFromHeader && _canAddRooms
            ? extendedFabClearance(context)
            : 16,
      ),
      itemCount: rooms.length + 2,
      itemBuilder: (context, index) {
        if (index == 0) {
          return _SpaceHeaderCard(
            key: _heroCardKey,
            nameKey: _heroNameKey,
            space: space,
            isActionPending:
                _isDeclinePending || _pendingJoinRoomIds.contains(_spaceId),
            onJoin: () => _join(space),
            onDeclineInvite: _declineSpaceInvite,
          );
        }
        if (index == rooms.length + 1) {
          return _buildFooter(
            isLoading: snapshot == null || snapshot.isLoading,
            hasMore: hasMore,
            isEmpty: rooms.isEmpty,
          );
        }

        final room = _withMembershipOverride(rooms[index - 1]);
        return SpaceRoomTile(
          key: ValueKey(room.roomId),
          room: room,
          isSelected: room.roomId == widget.selectedRoomId,
          isJoinPending: _pendingJoinRoomIds.contains(room.roomId),
          onTap: _tapHandler(room),
          onJoin: canActOnSpaceRoomMembership(room) ? () => _join(room) : null,
        );
      },
    );
  }

  Widget _buildFooter({
    required bool isLoading,
    required bool hasMore,
    required bool isEmpty,
  }) {
    final error = _error;
    if (error != null) {
      return StatusView.error(
        message: hubErrorMessage(
          context.l10n,
          context.l10n.spaceLeavePreviewFailed,
          error,
        ),
        onRetry: _retry,
      );
    }
    if (isLoading) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: DelayedProgressIndicator(),
      );
    }
    if (hasMore) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_paginate());
        }
      });
      return const SizedBox(height: 48);
    }
    if (isEmpty) {
      return StatusView(
        icon: Icons.meeting_room_outlined,
        message: context.l10n.spaceNoRooms,
        action: _canAddRooms
            ? FilledButton.tonalIcon(
                onPressed: _showAddRoomsMenu,
                icon: const Icon(Icons.add),
                label: Text(context.l10n.spaceAddRoomsTooltip),
              )
            : null,
      );
    }
    return const SizedBox.shrink();
  }
}

class _SpaceHeaderCard extends StatelessWidget {
  final Key nameKey;
  final SpaceRoom space;
  final bool isActionPending;
  final VoidCallback onJoin;
  final VoidCallback onDeclineInvite;

  const _SpaceHeaderCard({
    super.key,
    required this.nameKey,
    required this.space,
    required this.isActionPending,
    required this.onJoin,
    required this.onDeclineInvite,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final topic = space.topic;
    final isInvited = space.membership == SpaceRoomMembership.invited;
    final l10n = context.l10n;
    final joinLabel = spaceRoomJoinLabel(space, l10n);
    final canJoin = canActOnSpaceRoomMembership(space);
    final joinButtonLabel = canJoin && !isInvited
        ? space.joinAction == SpaceJoinAction.knock
              ? l10n.spaceAskToJoinSpace
              : l10n.spaceJoinSpace
        : joinLabel;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Avatar(
                name: space.name,
                avatarUrl: space.avatarUrl,
                roomId: space.isKnownRoom ? space.roomId : null,
                radius: 32,
                isSpace: true,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      space.name,
                      key: nameKey,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Icon(
                          joinRuleIcon(space.joinRule),
                          size: 16,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            [
                              spaceKindLabel(space.joinRule, l10n),
                              // Invites only carry stripped state, which has
                              // no member count.
                              if (space.joinedMembersCount > 0)
                                space.membersLabel(l10n),
                            ].join(l10n.spaceFactSeparator),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodyMedium?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (topic != null) ...[
            const SizedBox(height: 12),
            Text(
              topic,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodyMedium,
            ),
          ],
          if (joinLabel != null) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                FilledButton(
                  onPressed: canJoin && !isActionPending ? onJoin : null,
                  child: Text(joinButtonLabel!),
                ),
                if (isInvited) ...[
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: isActionPending ? null : onDeclineInvite,
                    child: Text(l10n.spaceDeclineInvite),
                  ),
                ],
                if (isActionPending) ...[
                  const SizedBox(width: 12),
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

enum _AddToSpaceAction { existingRooms, newRoom }

class _AddToSpaceSheet extends StatelessWidget {
  final String spaceName;

  const _AddToSpaceSheet({required this.spaceName});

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
                  l10n.spaceAddToSpaceTitle(spaceName),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.playlist_add),
              title: Text(l10n.spaceAddExistingRooms),
              subtitle: Text(l10n.spaceAddExistingRoomsSubtitle),
              onTap: () =>
                  Navigator.of(context).pop(_AddToSpaceAction.existingRooms),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.group_add_outlined),
              title: Text(l10n.spaceCreateRoomInSpace),
              subtitle: Text(l10n.spaceCreateRoomInSpaceSubtitle),
              onTap: () => Navigator.of(context).pop(_AddToSpaceAction.newRoom),
            ),
          ],
        ),
      ),
    );
  }
}
