import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/interrupted_room_folder_save.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/new_direct_chat_page.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/pages/room_link_sheet.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/pages/spaces/spaces_pane.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/request_generation.dart';
import 'package:meteor/pages/room_list/favourite_order.dart';
import 'package:meteor/pages/room_list/room_folder_editor_page.dart';
import 'package:meteor/pages/room_list/room_folders.dart';
import 'package:meteor/pages/room_list/room_folders_dialog.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_navigation.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/pages/room_list/room_switcher.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/pages/room_list/selected_room_key.dart';
import 'package:meteor/pages/room_list/sync_status_title.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/shortcuts_help_dialog.dart';
import 'package:meteor/widgets/account_switcher.dart';
import 'package:meteor/widgets/decline_invite_dialog.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/fab_clearance.dart';
import 'package:meteor/widgets/report_room_dialog.dart';
import 'package:meteor/widgets/transfers_button.dart';

/// The main room list entry page with responsive single-pane and two-pane modes.
///
/// This page keeps two-pane selection state locally while using real navigation
/// routes for narrow-screen chat pages. That lets Android predictive back pop a
/// chat route normally, while resize transitions can still restore the selected
/// room inside the two-pane layout.
///
/// While shown, it opens the links [MatrixLinkRouter] routes.
class RoomListPage extends StatefulWidget {
  const RoomListPage({
    this.pendingOpenRoomIdListenable,
    this.timelineFactory = NativeTimeline.new,
    super.key,
  });

  final ValueNotifier<String?>? pendingOpenRoomIdListenable;
  final ChatTimelineFactory timelineFactory;

  @override
  State<RoomListPage> createState() => _RoomListPageState();
}

class _RoomListPageState extends State<RoomListPage>
    implements MatrixLinkHandler {
  static const int _leftPaneFlex = 32;
  static const int _rightPaneFlex = 68;
  static const ScrollPhysics _roomListScrollPhysics = BouncingScrollPhysics(
    parent: AlwaysScrollableScrollPhysics(),
  );
  static const int _maxRecentRoomCount = 20;
  static const Duration _searchDebounce = Duration(milliseconds: 250);

  final GlobalKey<SpacesPaneState> _spacesPaneKey = GlobalKey();
  late final ScrollController _roomListScrollController;
  late final StreamSubscription _roomListSubscription;
  late final StreamSubscription _roomSummaryUpdateSubscription;
  late final StreamSubscription<OwnMembershipChange> _ownMembershipSubscription;
  List<RoomSummary> _serverRooms = [];
  List<RoomSummary> _rooms = [];
  List<RoomSummary> _filteredRooms = [];
  List<RoomSummary>? _sortedRoomsSource;
  List<RoomSummary> _sortedRooms = const [];
  final Set<String> _pendingInviteRoomIds = <String>{};

  /// Listenable so the single-pane room route, built once by its route,
  /// shows the pending state too.
  final ValueNotifier<Set<String>> _pendingLeaveRoomIds = ValueNotifier(
    const {},
  );
  final Set<String> _pendingPinRoomIds = <String>{};
  final Set<String> _pendingDirectRoomIds = <String>{};
  final Set<String> _pendingMuteRoomIds = <String>{};
  final Set<String> _pendingMarkUnreadRoomIds = <String>{};
  final Map<String, Route<Object?>> _leaveRoomRoutesToPop = {};
  final Map<String, bool> _pinOverrides = <String, bool>{};
  late final FavouriteOrderWrites _favouriteOrders = FavouriteOrderWrites(
    write: Hub.setRoomFavouriteOrders,
    onWritten: _handleFavouriteOrdersWritten,
  );

  /// The rows as they were when a favourite was lifted, shown until it is
  /// dropped so that sync cannot move the rows its indices refer to.
  List<RoomSummary>? _roomsWhileDragging;
  int? _dragStartIndex;
  int _favouriteDrag = 0;
  int _favouriteDragShown = 0;
  final Map<String, bool> _directOverrides = <String, bool>{};
  final Map<String, RoomNotificationMode> _notificationModeOverrides =
      <String, RoomNotificationMode>{};
  final Map<String, bool> _markedUnreadOverrides = <String, bool>{};
  final RoomFolderEdits _folderEdits = RoomFolderEdits();
  final SelectedRoomKey _responsiveChatRoomKey = SelectedRoomKey();
  final Map<String, FocusNode> _roomTileFocusNodes = <String, FocusNode>{};
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounceTimer;
  String _searchQuery = '';
  final RequestGeneration _roomListRequests = RequestGeneration();

  /// Summaries pushed since the latest room list request began, which its
  /// answer predates.
  final Map<String, RoomSummary> _summariesSinceRoomListRequest = {};
  RoomListFilter _filter = RoomListFilter.all;

  /// The custom folder chosen as the filter instead of [_filter].
  String? _folder;
  List<RoomSummary>? _foldersSource;
  List<RoomFolder> _folders = const [];
  List<RoomSummary>? _filterCountsSource;
  String? _filterCountsQuery;
  Map<RoomListFilter, int> _filterCounts = const {};
  List<RoomSummary>? _waitingChatsSource;
  int _waitingChats = 0;
  final List<String> _recentRoomIds = [];
  String? _selectedRoomId;

  /// The open room's last summary once the user is no longer in it, so its
  /// page stays open and says why instead of vanishing with the room.
  RoomSummary? _selectedRoomNoLongerJoined;
  String? _focusComposerOnOpenRoomId;
  RoomSummary? _roomToOpenAfterRouteClose;
  String? _activeRoomRouteId;
  GlobalKey? _activeRoomRouteKey;
  Route<void>? _activeRoomRoute;

  /// The event a room opened from a link shows first, until its page is
  /// built.
  ({String roomId, String eventId})? _linkedEvent;
  String? _roomRoutePopKeepsSelectionId;
  bool? _isTwoPane;
  bool _showSelectedRoomInlineInSinglePane = false;
  bool _isLoading = true;
  _RoomListSection _section = _RoomListSection.chats;
  NotificationCoordinator? _notificationCoordinator;

  @override
  void initState() {
    super.initState();
    _roomListScrollController = ScrollController();
    widget.pendingOpenRoomIdListenable?.addListener(_handlePendingOpenRoom);
    _searchController.addListener(_onSearchTextChanged);
    _roomListSubscription = HubEvents.roomList.listen(_applyPushedRoomList);
    _roomSummaryUpdateSubscription = HubEvents.roomSummary.listen((room) {
      if (!mounted) {
        return;
      }
      _summariesSinceRoomListRequest[room.id] = room;
      _applyRoomSummaryUpdate(room);
    });
    _ownMembershipSubscription = HubEvents.ownMembershipChanged.listen(
      _onOwnMembershipChanged,
    );
    unawaited(_refreshRoomList());
    // Links waiting for a session open once the page can navigate.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        MatrixLinkRouter.instance.attach(this);
      }
    });
  }

  /// A pushed room list is newer than any answer still in flight, and a
  /// pushed summary newer than that room in it.
  Future<void> _refreshRoomList() async {
    final request = _roomListRequests.begin();
    _summariesSinceRoomListRequest.clear();
    final List<RoomSummary> rooms;
    try {
      rooms = await Hub.roomList();
    } on HubException {
      // Sync keeps pushing `room_list` events; nothing to do here.
      return;
    }
    if (!request.isCurrent) {
      return;
    }
    final answeredIds = {for (final room in rooms) room.id};
    _applyServerRooms([
      for (final room in rooms) _summariesSinceRoomListRequest[room.id] ?? room,
      for (final room in _summariesSinceRoomListRequest.values)
        if (!answeredIds.contains(room.id)) room,
    ]);
  }

  void _applyPushedRoomList(List<RoomSummary> rooms) {
    _roomListRequests.invalidate();
    _summariesSinceRoomListRequest.clear();
    _applyServerRooms(rooms);
  }

  void _applyServerRooms(List<RoomSummary> serverRooms) {
    if (!mounted) {
      return;
    }

    setState(() {
      _isLoading = false;
      _serverRooms = serverRooms;
      _removeSyncedOverrides(serverRooms);
      _rooms = _applyRoomOverrides(serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
      if (_selectedRoomId != null &&
          _selectedRoomNoLongerJoined?.id != _selectedRoomId &&
          !_rooms.any((room) => room.id == _selectedRoomId)) {
        _selectedRoomId = null;
        _showSelectedRoomInlineInSinglePane = false;
        _notificationCoordinator?.setActiveRoom(null);
      }
    });
    _handlePendingOpenRoomAfterFrame();
  }

  void _handlePendingOpenRoomAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _handlePendingOpenRoom();
      }
    });
  }

  /// A room left in this app closes its page; one left elsewhere keeps it.
  void _onOwnMembershipChanged(OwnMembershipChange change) {
    if (change.roomId != _selectedRoomId ||
        change.membership == SpaceRoomMembership.joined ||
        _pendingLeaveRoomIds.value.contains(change.roomId)) {
      return;
    }
    _selectedRoomNoLongerJoined = _selectedRoom;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _notificationCoordinator = NotificationCoordinatorScope.of(context);
    _notificationCoordinator?.setActiveRoom(_selectedRoomId);
    _followBreakpoint(MediaQuery.widthOf(context) >= kTwoPaneBreakpoint);
  }

  /// Collapsing to a single pane keeps the selected room on screen instead
  /// of dropping back to the list.
  void _followBreakpoint(bool isTwoPane) {
    final wasTwoPane = _isTwoPane;
    if (wasTwoPane == isTwoPane) {
      return;
    }
    _isTwoPane = isTwoPane;
    _showSelectedRoomInlineInSinglePane =
        !isTwoPane && wasTwoPane == true && _selectedRoomId != null;
  }

  @override
  void dispose() {
    MatrixLinkRouter.instance.detach(this);
    widget.pendingOpenRoomIdListenable?.removeListener(_handlePendingOpenRoom);
    _notificationCoordinator?.setActiveRoom(null);
    _roomSummaryUpdateSubscription.cancel();
    _ownMembershipSubscription.cancel();
    _roomListSubscription.cancel();
    _roomListScrollController.dispose();
    _searchDebounceTimer?.cancel();
    _searchController.dispose();
    _pendingLeaveRoomIds.dispose();
    super.dispose();
  }

  RoomSummary? get _selectedRoom {
    if (_selectedRoomId == null) {
      return null;
    }

    for (final room in _rooms) {
      if (room.id == _selectedRoomId) {
        return room;
      }
    }
    if (_selectedRoomNoLongerJoined case final room?
        when room.id == _selectedRoomId) {
      return room;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return _ShortcutScope(
      actions: _shortcutActions,
      child: _isTwoPane! ? _buildTwoPaneLayout() : _buildSinglePaneLayout(),
    );
  }

  late final Map<Type, Action<Intent>> _shortcutActions = _chatShortcutActions(
    _shownChatRoom,
  );

  /// While focus is outside the chat room, e.g. in the room list's search
  /// field, room shortcuts are forwarded to [chatRoom].
  Map<Type, Action<Intent>> _chatShortcutActions(
    ChatRoomShortcutTarget? Function() chatRoom,
  ) {
    return {
      OpenRoomSwitcherIntent: AppShortcutAction<OpenRoomSwitcherIntent>(
        onInvoke: () => unawaited(_openRoomSwitcher()),
      ),
      ShowShortcutsHelpIntent: AppShortcutAction<ShowShortcutsHelpIntent>(
        onInvoke: () => unawaited(showShortcutsHelpDialog(context)),
      ),
      SearchRoomMessagesIntent: AppShortcutAction<SearchRoomMessagesIntent>(
        onInvoke: () => chatRoom()?.searchMessages(),
        enabledWhen: () => chatRoom() != null,
      ),
      FocusComposerIntent: AppShortcutAction<FocusComposerIntent>(
        onInvoke: () => chatRoom()?.focusComposer(),
        enabledWhen: () => chatRoom() != null,
      ),
      ReplyToAdjacentMessageIntent:
          AppShortcutAction<ReplyToAdjacentMessageIntent>.withIntent(
            onInvoke: (intent) =>
                chatRoom()?.replyToAdjacentMessage(older: intent.older),
            enabledWhen: () => chatRoom() != null,
          ),
      SwitchRoomIntent: AppShortcutAction<SwitchRoomIntent>.withIntent(
        onInvoke: _switchToAdjacentRoom,
      ),
    };
  }

  void _switchToAdjacentRoom(SwitchRoomIntent intent) {
    final room = adjacentRoom(
      shown: _sortedRoomsOf(_filteredRooms),
      order: [
        for (final room in _sortRooms(_rooms.where(_isListed).toList()))
          room.id,
      ],
      currentRoomId: _selectedRoomId,
      forward: intent.forward,
      unreadOnly: intent.unreadOnly,
    );
    if (room == null) {
      return;
    }
    _focusComposerOnOpenRoomId = room.id;
    unawaited(_switchToRoom(room));
  }

  ChatRoomShortcutTarget? _shownChatRoom() {
    final roomId = _selectedRoomId;
    if (roomId == null) {
      return null;
    }
    return _shortcutTargetOf(_responsiveChatRoomKey.keyOf(roomId));
  }

  ChatRoomShortcutTarget? _shortcutTargetOf(GlobalKey? key) {
    return switch (key?.currentState) {
      final ChatRoomShortcutTarget target => target,
      _ => null,
    };
  }

  Future<void> _openRoomSwitcher() async {
    final room = await showRoomSwitcher(
      context,
      rooms: _sortedRoomsOf(_rooms.where(_isListed).toList()),
      recentRoomIds: _recentRoomIds,
      currentRoomId: _selectedRoomId,
    );
    if (room == null || !mounted) {
      return;
    }
    _focusComposerOnOpenRoomId = room.id;
    unawaited(_switchToRoom(room));
  }

  /// Opens [room] in place of whatever room is showing. A single-pane room
  /// route is closed first, so its close handler opens [room] once it is gone
  /// instead of the new selection being stranded behind it.
  ///
  /// Pages above the room are closed one at a time through `maybePop`, so a
  /// page guarding unsaved work (an image editor, a send in progress) can
  /// refuse; the switch is then dropped rather than discarding that work.
  Future<void> _switchToRoom(RoomSummary room) async {
    if (_activeRoomRouteId != null) {
      _roomToOpenAfterRouteClose = room;
      final navigator = Navigator.of(context);
      final roomListRoute = ModalRoute.of(context);
      while (mounted &&
          identical(_roomToOpenAfterRouteClose, room) &&
          roomListRoute != null &&
          !roomListRoute.isCurrent) {
        late final Route<dynamic> topRoute;
        navigator.popUntil((route) {
          topRoute = route;
          return true;
        });
        await navigator.maybePop();
        if (topRoute.isActive) {
          if (identical(_roomToOpenAfterRouteClose, room)) {
            _roomToOpenAfterRouteClose = null;
            _focusComposerOnOpenRoomId = null;
          }
          return;
        }
      }
      return;
    }
    _showSelectedRoomInlineInSinglePane = false;
    _openRoom(
      room,
      isTwoPane: MediaQuery.widthOf(context) >= kTwoPaneBreakpoint,
    );
  }

  // ---------------------------------------------------------------------------
  // Single-pane layout: show the room list, or keep the active chat visible when
  // resizing from two-pane to single-pane.
  // ---------------------------------------------------------------------------

  Widget _buildSinglePaneLayout() {
    final selectedRoom = _showSelectedRoomInlineInSinglePane
        ? _selectedRoom
        : null;
    if (selectedRoom != null && _activeRoomRouteId == null) {
      return _buildSinglePaneInlineRoom(selectedRoom);
    }

    return _buildSinglePaneList();
  }

  Widget _buildSinglePaneInlineRoom(RoomSummary selectedRoom) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          _closeSinglePaneInlineRoom();
        }
      },
      child: ChatRoomPage(
        key: _responsiveChatRoomKey.keyFor(selectedRoom.id),
        roomId: selectedRoom.id,
        roomName: selectedRoom.name,
        initialJumpEventId: _linkedEventIn(selectedRoom.id),
        directUserId: selectedRoom.directUserId,
        joinedMembersCount: selectedRoom.joinedMembersCount,
        successor: selectedRoom.successor,
        predecessor: selectedRoom.predecessor,
        unreadMentionsCount: selectedRoom.unreadMentionsCount,
        timelineFactory: widget.timelineFactory,
        focusComposerOnOpen: _takeFocusComposerOnOpen(selectedRoom.id),
        onBack: _closeSinglePaneInlineRoom,
        onLeaveRoom: ({bool confirmed = false}) =>
            _leaveRoom(selectedRoom, confirmed: confirmed),
        isLeaveRoomPending: _pendingLeaveRoomIds.value.contains(
          selectedRoom.id,
        ),
      ),
    );
  }

  Widget _buildSinglePaneList() {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final isChats = _section == _RoomListSection.chats;

    return Scaffold(
      appBar: isChats
          ? AppBar(
              title: const SyncStatusTitle(),
              backgroundColor: colorScheme.surface,
              surfaceTintColor: Colors.transparent,
              scrolledUnderElevation: 0,
              actions: [
                const TransfersButton(),
                IconButton(
                  tooltip: l10n.settingsTitle,
                  icon: const Icon(Icons.settings),
                  onPressed: _openSettings,
                ),
                const AccountSwitcherButton(),
                const SizedBox(width: 4),
              ],
            )
          : null,
      body: Column(
        children: [
          // The spaces section has no app bar to sit under.
          if (isChats) const VoicePlaybackBar(),
          Expanded(child: _buildSinglePaneSections()),
        ],
      ),
      floatingActionButton: isChats
          ? FloatingActionButton.extended(
              heroTag: null,
              onPressed: _openNewChatActions,
              icon: const Icon(Icons.add),
              label: Text(l10n.roomListNewChat),
            )
          : null,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _section.index,
        onDestinationSelected: _selectSection,
        destinations: [
          NavigationDestination(
            icon: _ChatsIcon(waitingCount: _waitingChatsCount),
            selectedIcon: _ChatsIcon(
              waitingCount: _waitingChatsCount,
              isSelected: true,
            ),
            label: l10n.roomListChats,
          ),
          NavigationDestination(
            icon: _SpacesIcon(inviteCount: _spaceInvites.length),
            selectedIcon: _SpacesIcon(
              inviteCount: _spaceInvites.length,
              isSelected: true,
            ),
            label: l10n.roomListSpaces,
          ),
        ],
      ),
    );
  }

  Widget _buildSinglePaneSections() {
    return IndexedStack(
      index: _section.index,
      children: [
        Column(
          children: [
            RoomSearchBar(controller: _searchController),
            _buildFilterBar(),
            Expanded(child: _buildRoomListBody(isTwoPane: false)),
          ],
        ),
        SafeArea(bottom: false, child: _buildSpacesPane(isTwoPane: false)),
      ],
    );
  }

  Widget _buildSpacesPane({required bool isTwoPane}) {
    return SpacesPane(
      key: _spacesPaneKey,
      spaceInvites: _spaceInvites,
      selectedRoomId: isTwoPane ? _selectedRoomId : null,
      isActive: _section == _RoomListSection.spaces,
      isTwoPane: isTwoPane,
      onOpenRoom: _openSpaceRoom,
      onOpenSettings: _openSettings,
    );
  }

  void _selectSection(int index) {
    setState(() => _section = _RoomListSection.values[index]);
  }

  // ---------------------------------------------------------------------------
  // Two-pane layout: room list on the left, chat detail on the right.
  // ---------------------------------------------------------------------------

  Widget _buildTwoPaneLayout() {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Scaffold(
      backgroundColor: colorScheme.surfaceContainer,
      body: Row(
        children: [
          NavigationRail(
            backgroundColor: Colors.transparent,
            selectedIndex: _section.index,
            onDestinationSelected: _selectSection,
            labelType: NavigationRailLabelType.all,
            groupAlignment: -1,
            destinations: [
              NavigationRailDestination(
                icon: _ChatsIcon(waitingCount: _waitingChatsCount),
                selectedIcon: _ChatsIcon(
                  waitingCount: _waitingChatsCount,
                  isSelected: true,
                ),
                label: Text(l10n.roomListChats),
              ),
              NavigationRailDestination(
                icon: _SpacesIcon(inviteCount: _spaceInvites.length),
                selectedIcon: _SpacesIcon(
                  inviteCount: _spaceInvites.length,
                  isSelected: true,
                ),
                label: Text(l10n.roomListSpaces),
              ),
            ],
          ),
          Expanded(
            flex: _leftPaneFlex,
            child: IndexedStack(
              index: _section.index,
              children: [
                Stack(
                  children: [
                    Column(
                      children: [
                        // Lines the title up with the chat header inside the
                        // inset detail pane.
                        const SizedBox(height: 8),
                        _RoomListHeader(onOpenSettings: _openSettings),
                        if (_selectedRoom == null)
                          const VoicePlaybackBar(inset: true),
                        RoomSearchBar(controller: _searchController),
                        _buildFilterBar(),
                        Expanded(child: _buildRoomListBody(isTwoPane: true)),
                      ],
                    ),
                    PositionedDirectional(
                      end: kFloatingActionButtonMargin,
                      bottom: floatingFabBottomOffset(context),
                      child: FloatingActionButton.extended(
                        heroTag: null,
                        onPressed: _openNewChatActions,
                        icon: const Icon(Icons.add),
                        label: Text(l10n.roomListNewChat),
                      ),
                    ),
                  ],
                ),
                _buildSpacesPane(isTwoPane: true),
              ],
            ),
          ),
          Expanded(
            flex: _rightPaneFlex,
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(0, 8, 8, 8),
              child: Material(
                color: colorScheme.surface,
                clipBehavior: Clip.antiAlias,
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.all(Radius.circular(24)),
                ),
                child: _buildDetailPane(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDetailPane() {
    final selectedRoom = _selectedRoom;
    if (selectedRoom == null) {
      return const _ChatPlaceholder();
    }

    return ChatRoomPage(
      key: _responsiveChatRoomKey.keyFor(selectedRoom.id),
      roomId: selectedRoom.id,
      roomName: selectedRoom.name,
      initialJumpEventId: _linkedEventIn(selectedRoom.id),
      directUserId: selectedRoom.directUserId,
      joinedMembersCount: selectedRoom.joinedMembersCount,
      successor: selectedRoom.successor,
      predecessor: selectedRoom.predecessor,
      unreadMentionsCount: selectedRoom.unreadMentionsCount,
      timelineFactory: widget.timelineFactory,
      focusComposerOnOpen: _takeFocusComposerOnOpen(selectedRoom.id),
      onLeaveRoom: ({bool confirmed = false}) =>
          _leaveRoom(selectedRoom, confirmed: confirmed),
      isLeaveRoomPending: _pendingLeaveRoomIds.value.contains(selectedRoom.id),
    );
  }

  // ---------------------------------------------------------------------------
  // Shared helpers
  // ---------------------------------------------------------------------------

  Widget _buildFilterBar() {
    return RoomListFilterBar(
      selected: _filter,
      counts: _filterCountsOf(_rooms, _searchQuery),
      onSelected: _onFilterSelected,
      folders: _roomFolders,
      selectedFolder: _shownFolder,
      onFolderSelected: _onFolderSelected,
      onEditFolder: (name) => unawaited(_openFolderEditor(name)),
      onDeleteFolder: (name) => unawaited(_deleteFolder(name)),
      onNewFolder: () => unawaited(_openFolderEditor(null)),
    );
  }

  Widget _buildRoomListBody({required bool isTwoPane}) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (!_rooms.any(_isListed)) {
      return const _EmptyState();
    }

    if (_filteredRooms.isEmpty) {
      return _NoSearchResultsState(
        query: _searchQuery,
        filter: _filter,
        folder: _shownFolder,
      );
    }

    return _buildRoomList(isTwoPane: isTwoPane);
  }

  Widget _buildRoomList({required bool isTwoPane}) {
    final sortedRooms = _roomsWhileDragging ?? _sortedRoomsOf(_filteredRooms);
    final indexByRoomId = {
      for (final (index, room) in sortedRooms.indexed) room.id: index,
    };
    final platform = Theme.of(context).platform;

    Widget rowAt(int index, {int? reorderIndex}) {
      final room = sortedRooms[index];
      final tile = _RoomTileFocusHandoff(
        key: ValueKey(room.id),
        roomId: room.id,
        index: index,
        focusNodes: _roomTileFocusNodes,
        onRemovedWhileFocused: _handOffRoomTileFocus,
        child: _buildSelectableRoomTile(
          room,
          isTwoPane: isTwoPane,
          reorderIndex: reorderIndex,
        ),
      );
      if (reorderIndex == null) {
        return tile;
      }
      return _FavouriteMoveShortcuts(
        key: ValueKey(room.id),
        platform: platform,
        onMove: (offset) => _moveFavouriteBy(room.id, offset),
        child: tile,
      );
    }

    // A row that moves keeps its element, and with it its focus, instead of
    // being rebuilt from scratch at its new index.
    SliverList rowsBetween(int start, int end) => SliverList(
      delegate: SliverChildBuilderDelegate(
        (context, index) => rowAt(start + index),
        childCount: end - start,
        findChildIndexCallback: (key) {
          final index = key is ValueKey<String>
              ? indexByRoomId[key.value]
              : null;
          return index != null && index >= start && index < end
              ? index - start
              : null;
        },
      ),
    );

    final fabClearance = SliverPadding(
      padding: EdgeInsets.only(bottom: extendedFabClearance(context)),
    );

    final favourites = _reorderableFavouritesRange(sortedRooms);
    if (favourites == null) {
      return CustomScrollView(
        controller: _roomListScrollController,
        physics: _roomListScrollPhysics,
        slivers: [rowsBetween(0, sortedRooms.length), fabClearance],
      );
    }
    final (:start, :end) = favourites;
    return CustomScrollView(
      controller: _roomListScrollController,
      physics: _roomListScrollPhysics,
      slivers: [
        rowsBetween(0, start),
        SliverReorderableList(
          itemCount: end - start,
          onReorderStart: (index) => _startFavouriteDrag(sortedRooms, index),
          onReorderEnd: (insertIndex) {
            // The list only reports a drop that moves the row.
            final start = _dragStartIndex;
            if (start == null ||
                insertIndex == start ||
                insertIndex == start + 1) {
              setState(_endFavouriteDrag);
            }
          },
          onReorderItem: (from, to) =>
              _dropFavourite(sortedRooms.sublist(start, end), from, to),
          proxyDecorator: (child, index, animation) {
            final drag = _favouriteDrag;
            return _FavouriteDragProxy(
              room: sortedRooms[start + index],
              lift: animation,
              onShown: () => _favouriteDragShown = drag,
              onGone: () => _handleFavouriteDragProxyGone(drag),
            );
          },
          itemBuilder: (context, index) =>
              rowAt(start + index, reorderIndex: index),
        ),
        rowsBetween(end, sortedRooms.length),
        fabClearance,
      ],
    );
  }

  Widget _buildSelectableRoomTile(
    RoomSummary room, {
    required bool isTwoPane,
    int? reorderIndex,
  }) {
    final isOpen = isTwoPane && room.id == _selectedRoomId;
    return _SelectableRoomTile(
      room: room,
      isSelected: isOpen,
      reorderIndex: reorderIndex,
      onPinToggle: () => _togglePin(room.id),
      onDirectToggle: () => _toggleDirect(room.id),
      onMuteToggle: () => _toggleMute(room.id),
      onMarkUnreadToggle: isOpen ? null : () => _toggleMarkedUnread(room.id),
      onEditFolders: () => unawaited(_editRoomFolders(room.id)),
      onTap: room.isInvited
          ? null
          : () => _openRoom(room, isTwoPane: isTwoPane),
      onAcceptInvite: room.isInvited ? () => _acceptInvite(room.id) : null,
      onRejectInvite: room.isInvited ? () => _rejectInvite(room.id) : null,
      onDeclineAndBlockInvite: room.isInvited
          ? () => _declineAndBlockInvite(room)
          : null,
      onLeaveRoom: room.isInvited ? null : () => _leaveRoom(room),
      onReportRoom: room.isInvited ? null : () => _reportRoom(room),
      isInviteActionPending: _pendingInviteRoomIds.contains(room.id),
      isLeaveRoomPending: _pendingLeaveRoomIds.value.contains(room.id),
      isPinActionPending: _pendingPinRoomIds.contains(room.id),
      isDirectActionPending: _pendingDirectRoomIds.contains(room.id),
      isMuteActionPending: _pendingMuteRoomIds.contains(room.id),
      isMarkUnreadActionPending: _pendingMarkUnreadRoomIds.contains(room.id),
    );
  }

  /// Gives focus back once the focused room [roomId] lost its tile: to the
  /// room's new tile when it is still listed, as the favourites' reorderable
  /// list builds a row anew whenever its index changes or it moves between
  /// sections; otherwise to the tile that took over [index], e.g. when
  /// opening the room dropped it out of the active filter.
  void _handOffRoomTileFocus(String roomId, int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final rooms = _roomsWhileDragging ?? _sortedRoomsOf(_filteredRooms);
      if (rooms.isEmpty) {
        return;
      }
      final focusedRoomId = rooms.any((room) => room.id == roomId)
          ? roomId
          : rooms[min(index, rooms.length - 1)].id;
      final tile = _roomTileFocusNodes[focusedRoomId];
      if (tile == null || tile.hasFocus) {
        return;
      }
      tile.traversalDescendants.firstOrNull?.requestFocus();
    });
  }

  Future<void> _acceptInvite(String roomId) => _runInviteAction(
    roomId,
    Hub.acceptRoomInvite,
    failureMessage: (l10n) => l10n.roomListAcceptInviteFailed,
  );

  Future<bool> _rejectInvite(String roomId) => _runInviteAction(
    roomId,
    Hub.rejectRoomInvite,
    failureMessage: (l10n) => l10n.roomListRejectInviteFailed,
  );

  Future<void> _declineAndBlockInvite(RoomSummary room) async {
    final choice = await showDeclineInviteDialog(context, room);
    if (!mounted || choice == null) return;
    if (!await _rejectInvite(room.id) || !mounted) return;
    await applyDeclineInviteChoice(context, roomId: room.id, choice: choice);
  }

  /// Returns whether the action succeeded.
  Future<bool> _runInviteAction(
    String roomId,
    Future<void> Function(String roomId) action, {
    required _FailureMessage failureMessage,
  }) async {
    if (_pendingInviteRoomIds.contains(roomId)) {
      return false;
    }

    setState(() {
      _pendingInviteRoomIds.add(roomId);
    });
    HubException? error;
    try {
      await action(roomId);
    } on HubException catch (exception) {
      error = exception;
    }
    _handleInviteActionResponse(
      roomId: roomId,
      error: error,
      failureMessage: failureMessage,
    );
    return error == null;
  }

  Future<void> _reportRoom(RoomSummary room) async {
    final outcome = await reportRoom(
      context,
      roomId: room.id,
      roomName: room.name,
      offerLeave: true,
    );
    if (!mounted || outcome == null || !outcome.leave) return;
    await _leaveRoom(room, confirmed: true);
  }

  Future<void> _leaveRoom(
    RoomSummary room, {
    bool confirmed = false,
    Route<Object?>? roomRouteToPop,
  }) async {
    if (_pendingLeaveRoomIds.value.contains(room.id)) {
      return;
    }

    if (!confirmed && !await _confirmLeaveRoom(room)) {
      return;
    }
    if (!mounted) {
      return;
    }

    setState(() {
      _pendingLeaveRoomIds.value = {..._pendingLeaveRoomIds.value, room.id};
      if (roomRouteToPop != null) {
        _leaveRoomRoutesToPop[room.id] = roomRouteToPop;
      }
    });
    HubException? error;
    try {
      await Hub.leaveRoom(room.id);
    } on HubException catch (exception) {
      error = exception;
    }
    _handleLeaveRoomResponse(room.id, error: error);
  }

  Future<bool> _confirmLeaveRoom(RoomSummary room) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.roomListLeaveRoomTitle),
        content: Text(context.l10n.roomListLeaveRoomMessage(room.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.roomListLeave),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  void _openRoom(RoomSummary room, {required bool isTwoPane}) {
    // Whatever was still waiting for its room must not pull the user away
    // from the one chosen now.
    widget.pendingOpenRoomIdListenable?.value = null;
    _recentRoomIds
      ..remove(room.id)
      ..insert(0, room.id);
    if (_recentRoomIds.length > _maxRecentRoomCount) {
      _recentRoomIds.removeLast();
    }
    final wasMarkedUnread = (_findRoom(room.id) ?? room).isMarkedUnread;
    setState(() {
      _selectedRoomId = room.id;
      _selectedRoomNoLongerJoined = null;
      _markedUnreadOverrides.remove(room.id);
      _rooms = _markRoomAsReadLocally(_rooms, room.id);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    _notificationCoordinator?.setActiveRoom(room.id);
    if (wasMarkedUnread) {
      unawaited(_clearMarkedUnreadOnOpen(room.id));
    }

    if (isTwoPane) {
      return;
    }

    _pushRoomRoute(room);
  }

  /// Opens a room picked from a space. It may have been joined so recently
  /// that the room list has not caught up yet, or that its name has not been
  /// synced, so the hierarchy's name stands in.
  Future<void> _openSpaceRoom(SpaceRoom spaceRoom) async {
    final roomId = spaceRoom.roomId;
    var room = _findRoom(roomId);
    if (room == null) {
      await _refreshRoomList();
      if (!mounted) {
        return;
      }
      room = _findRoom(roomId);
    }
    if (room == null || room.name == roomId) {
      room = (room ?? RoomSummary(id: roomId, name: roomId)).copyWith(
        name: spaceRoom.name,
      );
    }
    _openRoom(
      room,
      isTwoPane: MediaQuery.widthOf(context) >= kTwoPaneBreakpoint,
    );
  }

  // ---------------------------------------------------------------------------
  // Matrix links
  // ---------------------------------------------------------------------------

  @override
  void openRoomLink(MatrixRoomLink link) => unawaited(_openRoomLink(link));

  @override
  void openUserLink(MatrixUserLink link) {
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) =>
              UserProfilePage(userId: link.userId, displayName: link.userId),
        ),
      ),
    );
  }

  Future<void> _openRoomLink(MatrixRoomLink link) async {
    var known = _joinedRoomFor(link.roomIdOrAlias);
    if (known == null) {
      // The room may have been joined just now, e.g. a room's upgraded
      // successor, before the room list caught up.
      await _refreshRoomList();
      if (!mounted) {
        return;
      }
      known = _joinedRoomFor(link.roomIdOrAlias);
    }
    if (known != null) {
      known.isSpace
          ? _showLinkedSpace(
              SpaceRoom(
                roomId: known.id,
                name: known.name,
                avatarUrl: known.avatarUrl,
                isSpace: true,
                membership: SpaceRoomMembership.joined,
              ),
            )
          : _showLinkedRoom(known, eventId: link.eventId);
      return;
    }

    _popToRoomList();
    final joined = await showRoomLinkSheet(context, link);
    if (!mounted || joined == null) {
      return;
    }
    if (joined.isSpace) {
      _showLinkedSpace(_joinedSpaceFrom(joined));
      return;
    }
    var room = _findRoom(joined.roomId);
    if (room == null) {
      await _refreshRoomList();
      if (!mounted) {
        return;
      }
      room = _findRoom(joined.roomId);
    }
    _showLinkedRoom(
      room ?? RoomSummary(id: joined.roomId, name: joined.name),
      eventId: link.eventId,
    );
  }

  /// A joined room or space by its ID or one of its aliases.
  RoomSummary? _joinedRoomFor(String roomIdOrAlias) {
    for (final room in _serverRooms) {
      if (!room.isInvited &&
          (room.id == roomIdOrAlias || room.aliases.contains(roomIdOrAlias))) {
        return room;
      }
    }
    return null;
  }

  SpaceRoom _joinedSpaceFrom(DiscoverRoomEntry space) => SpaceRoom(
    roomId: space.roomId,
    name: space.name,
    canonicalAlias: space.alias.startsWith('#') ? space.alias : null,
    avatarUrl: space.avatarUrl,
    isSpace: true,
    membership: SpaceRoomMembership.joined,
  );

  /// Closes whatever was opened on top of this page, including a chat route,
  /// so the link's destination shows right away.
  void _popToRoomList() {
    final ownRoute = ModalRoute.of(context);
    if (ownRoute != null) {
      Navigator.of(context).popUntil((route) => route == ownRoute);
    }
  }

  void _showLinkedSpace(SpaceRoom space) {
    _popToRoomList();
    setState(() => _section = _RoomListSection.spaces);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _spacesPaneKey.currentState?.showSpace(space);
      }
    });
  }

  /// Shows [room], scrolled to [eventId] if given. A room that is open
  /// already keeps its page, which jumps to the event.
  void _showLinkedRoom(RoomSummary room, {String? eventId}) {
    final navigator = Navigator.of(context);
    final shownPage = _shownChatRoomPage(room.id);
    if (shownPage != null) {
      final pageRoute = _activeRoomRouteId == room.id
          ? _activeRoomRoute
          : ModalRoute.of(context);
      navigator.popUntil((route) => route == pageRoute);
      if (eventId != null) {
        shownPage.showEvent(eventId);
      }
      return;
    }

    _linkedEvent = eventId == null ? null : (roomId: room.id, eventId: eventId);
    if (_activeRoomRouteId != null) {
      // The room opens once the current chat route has closed.
      _roomToOpenAfterRouteClose = room;
      _popToRoomList();
      return;
    }
    _popToRoomList();
    _showSelectedRoomInlineInSinglePane = false;
    _openRoom(
      room,
      isTwoPane: MediaQuery.widthOf(context) >= kTwoPaneBreakpoint,
    );
  }

  ChatRoomLinkTarget? _shownChatRoomPage(String roomId) {
    if (_selectedRoomId != roomId) {
      return null;
    }
    final key = _activeRoomRouteId == roomId
        ? _activeRoomRouteKey
        : _responsiveChatRoomKey.keyOf(roomId);
    return switch (key?.currentState) {
      final ChatRoomLinkTarget page => page,
      _ => null,
    };
  }

  /// The event to show first when the page for [roomId] is built now.
  /// Pages read it once, when they are created, so it is dropped after this
  /// frame.
  String? _linkedEventIn(String roomId) {
    final linkedEvent = _linkedEvent;
    if (linkedEvent == null || linkedEvent.roomId != roomId) {
      return null;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_linkedEvent, linkedEvent)) {
        _linkedEvent = null;
      }
    });
    return linkedEvent.eventId;
  }

  /// Whether the page for [roomId] created now should focus its composer.
  /// Only the page the room switcher opened does, so like
  /// [_linkedEventIn] the request is dropped after this frame; rooms opened
  /// later the usual way leave the focus where it is.
  bool _takeFocusComposerOnOpen(String roomId) {
    if (_focusComposerOnOpenRoomId != roomId) {
      return false;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_focusComposerOnOpenRoomId == roomId) {
        _focusComposerOnOpenRoomId = null;
      }
    });
    return true;
  }

  void _closeSinglePaneInlineRoom() {
    setState(() {
      _selectedRoomId = null;
      _showSelectedRoomInlineInSinglePane = false;
      _filteredRooms = _filterRooms(_searchQuery);
    });
    _notificationCoordinator?.setActiveRoom(null);
  }

  void _handlePendingOpenRoom() {
    final roomId = widget.pendingOpenRoomIdListenable?.value;
    if (roomId == null || roomId.isEmpty || !mounted) {
      return;
    }

    // A push can arrive before sync tells about the room. Until then it is
    // unknown whether this is a chat or an invite, so the request stays, and
    // the next update of the list answers it.
    final room =
        _findRoom(roomId) ??
        _serverRooms.where((room) => room.id == roomId).firstOrNull;
    if (room == null) {
      return;
    }

    widget.pendingOpenRoomIdListenable?.value = null;

    if (room.isInvited) {
      // An invite has no chat to show and nothing could be sent from it: it
      // is accepted or declined in the list.
      _popToRoomList();
      return;
    }

    final isTwoPane = MediaQuery.widthOf(context) >= kTwoPaneBreakpoint;
    if (_selectedRoomId == roomId) {
      _notificationCoordinator?.setActiveRoom(roomId);
      if (!isTwoPane && _activeRoomRouteId == null) {
        _pushRoomRoute(room);
      }
      return;
    }

    unawaited(_switchToRoom(room));
  }

  void _pushRoomRoute(RoomSummary room) {
    if (_activeRoomRouteId != null) {
      return;
    }

    _activeRoomRouteId = room.id;
    // A fresh key per push: while switching rooms the closing route is still
    // animating out when the next one is pushed.
    final chatRoomKey = _activeRoomRouteKey = GlobalKey();
    final initialJumpEventId = _linkedEventIn(room.id);
    final focusComposerOnOpen = _takeFocusComposerOnOpen(room.id);
    final route = _activeRoomRoute = MaterialPageRoute<void>(
      builder: (routeContext) => _ShortcutScope(
        actions: _chatShortcutActions(() => _shortcutTargetOf(chatRoomKey)),
        child: ValueListenableBuilder(
          valueListenable: _pendingLeaveRoomIds,
          builder: (context, pendingLeaveRoomIds, _) => ChatRoomPage(
            key: chatRoomKey,
            roomId: room.id,
            roomName: room.name,
            initialJumpEventId: initialJumpEventId,
            directUserId: room.directUserId,
            joinedMembersCount: room.joinedMembersCount,
            successor: room.successor,
            predecessor: room.predecessor,
            unreadMentionsCount: room.unreadMentionsCount,
            timelineFactory: widget.timelineFactory,
            focusComposerOnOpen: focusComposerOnOpen,
            onBack: () => Navigator.of(routeContext).pop(),
            onEnterTwoPane: () =>
                _moveRoomRouteToTwoPane(room.id, routeContext),
            onLeaveRoom: ({bool confirmed = false}) => _leaveRoom(
              room,
              confirmed: confirmed,
              roomRouteToPop: ModalRoute.of(routeContext),
            ),
            isLeaveRoomPending: pendingLeaveRoomIds.contains(room.id),
          ),
        ),
      ),
    );
    unawaited(
      Navigator.of(context)
          .push(route)
          .then((_) => _handleRoomRouteClosed(room.id)),
    );
  }

  void _moveRoomRouteToTwoPane(String roomId, BuildContext routeContext) {
    _roomRoutePopKeepsSelectionId = roomId;
    Navigator.of(routeContext).pop();
  }

  void _handleRoomRouteClosed(String roomId) {
    if (_activeRoomRouteId == roomId) {
      _activeRoomRouteId = null;
      _activeRoomRouteKey = null;
      _activeRoomRoute = null;
    }

    final roomToOpen = _roomToOpenAfterRouteClose;
    if (roomToOpen != null) {
      _roomToOpenAfterRouteClose = null;
      if (mounted) {
        _openRoom(
          roomToOpen,
          isTwoPane: MediaQuery.widthOf(context) >= kTwoPaneBreakpoint,
        );
      }
      return;
    }

    final shouldKeepSelection = _roomRoutePopKeepsSelectionId == roomId;
    if (shouldKeepSelection) {
      _roomRoutePopKeepsSelectionId = null;
    }

    if (!mounted || shouldKeepSelection || _selectedRoomId != roomId) {
      return;
    }

    setState(() {
      _selectedRoomId = null;
      _showSelectedRoomInlineInSinglePane = false;
      _filteredRooms = _filterRooms(_searchQuery);
    });
    _notificationCoordinator?.setActiveRoom(null);
  }

  void _onSearchTextChanged() {
    _searchDebounceTimer?.cancel();
    if (_searchController.text == _searchQuery) {
      return;
    }
    _searchDebounceTimer = Timer(_searchDebounce, () {
      final query = _searchController.text;
      setState(() {
        _searchQuery = query;
        _filteredRooms = _filterRooms(query);
      });
    });
  }

  void _onFilterSelected(RoomListFilter filter) {
    setState(() {
      _filter = filter;
      _folder = null;
      _filteredRooms = _filterRooms(_searchQuery);
    });
  }

  void _onFolderSelected(String? folder) {
    setState(() {
      _folder = folder;
      _filter = RoomListFilter.all;
      _filteredRooms = _filterRooms(_searchQuery);
    });
  }

  /// The open room follows the filter like any other: once reading it drops
  /// it out, it leaves the list while its chat stays open.
  List<RoomSummary> _filterRooms(String query) {
    final normalizedQuery = query.trim().toLowerCase();
    final folder = _shownFolder;
    return _rooms
        .where(
          (room) =>
              _isListed(room) &&
              _matchesSearch(room, normalizedQuery) &&
              _filter.matches(room) &&
              (folder == null || room.folders.contains(folder)),
        )
        .toList();
  }

  /// The custom folders of the listed rooms, collected again only when the
  /// rooms change.
  List<RoomFolder> get _roomFolders {
    if (!identical(_rooms, _foldersSource)) {
      _foldersSource = _rooms;
      _folders = roomFoldersOf(_rooms.where(_isListed));
    }
    return _folders;
  }

  /// The chosen folder while it exists; once its last room leaves it, here
  /// or on another device, every room shows again.
  String? get _shownFolder {
    final folder = _folder;
    if (folder == null) {
      return null;
    }
    return _roomFolders.any((candidate) => candidate.name == folder)
        ? folder
        : null;
  }

  /// A room the user followed to its upgraded successor is listed as that
  /// successor; it stays known, so that the successor's link to its history
  /// opens it.
  static bool _isListed(RoomSummary room) => !room.isOutdatedVersion;

  static bool _matchesSearch(RoomSummary room, String normalizedQuery) =>
      normalizedQuery.isEmpty ||
      room.name.toLowerCase().contains(normalizedQuery);

  /// Like [_sortedRoomsOf], recounted only when the rooms or the query change
  /// rather than on every rebuild.
  Map<RoomListFilter, int> _filterCountsOf(
    List<RoomSummary> rooms,
    String query,
  ) {
    if (!identical(rooms, _filterCountsSource) || query != _filterCountsQuery) {
      _filterCountsSource = rooms;
      _filterCountsQuery = query;
      final normalizedQuery = query.trim().toLowerCase();
      _filterCounts = RoomListFilter.countsOf(
        rooms.where(
          (room) => _isListed(room) && _matchesSearch(room, normalizedQuery),
        ),
      );
    }
    return _filterCounts;
  }

  /// The chats that wait for the user, badged on the Chats destination so
  /// they show while the Spaces destination is open; recounted only when the
  /// rooms change.
  int get _waitingChatsCount {
    if (!identical(_rooms, _waitingChatsSource)) {
      _waitingChatsSource = _rooms;
      _waitingChats = _rooms
          .where((room) => _isListed(room) && (room.isInvited || room.isUnread))
          .length;
    }
    return _waitingChats;
  }

  void _applyRoomSummaryUpdate(RoomSummary updatedRoom) {
    final nextServerRooms = List<RoomSummary>.of(_serverRooms);
    final index = nextServerRooms.indexWhere(
      (room) => room.id == updatedRoom.id,
    );
    if (index >= 0) {
      nextServerRooms[index] = updatedRoom;
    } else {
      nextServerRooms.add(updatedRoom);
    }

    setState(() {
      _isLoading = false;
      _serverRooms = nextServerRooms;
      _removeSyncedOverrides(_serverRooms);
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    if (widget.pendingOpenRoomIdListenable?.value == updatedRoom.id) {
      _handlePendingOpenRoomAfterFrame();
    }
  }

  /// Spaces are reached through the Spaces destination, so they never show up
  /// among the chats.
  List<RoomSummary> _applyRoomOverrides(List<RoomSummary> rooms) {
    final chats = rooms.where((room) => !room.isSpace).toList(growable: false);
    return _markRoomAsReadLocally(
      _applyMarkedUnreadOverrides(
        _applyNotificationModeOverrides(
          _applyDirectOverrides(
            _folderEdits.apply(
              _favouriteOrders.apply(_applyPinOverrides(chats)),
            ),
          ),
        ),
      ),
      _selectedRoomId,
    );
  }

  List<RoomSummary> get _spaceInvites => _serverRooms
      .where((room) => room.isSpace && room.isInvited)
      .toList(growable: false);

  List<RoomSummary> _applyPinOverrides(List<RoomSummary> rooms) {
    if (_pinOverrides.isEmpty) {
      return rooms;
    }

    return rooms
        .map((room) {
          final isPinned = _pinOverrides[room.id];
          return isPinned == null ? room : room.copyWith(isPinned: isPinned);
        })
        .toList(growable: false);
  }

  List<RoomSummary> _applyDirectOverrides(List<RoomSummary> rooms) {
    if (_directOverrides.isEmpty) {
      return rooms;
    }

    return rooms
        .map((room) {
          final isDirect = _directOverrides[room.id];
          return isDirect == null ? room : room.copyWith(isDirect: isDirect);
        })
        .toList(growable: false);
  }

  List<RoomSummary> _applyNotificationModeOverrides(List<RoomSummary> rooms) {
    if (_notificationModeOverrides.isEmpty) {
      return rooms;
    }

    return rooms
        .map((room) {
          final mode = _notificationModeOverrides[room.id];
          return mode == null ? room : room.copyWith(notificationMode: mode);
        })
        .toList(growable: false);
  }

  List<RoomSummary> _applyMarkedUnreadOverrides(List<RoomSummary> rooms) {
    if (_markedUnreadOverrides.isEmpty) {
      return rooms;
    }

    return rooms
        .map((room) {
          final isMarkedUnread = _markedUnreadOverrides[room.id];
          return isMarkedUnread == null
              ? room
              : room.copyWith(isMarkedUnread: isMarkedUnread);
        })
        .toList(growable: false);
  }

  void _removeSyncedOverrides(List<RoomSummary> serverRooms) {
    _favouriteOrders.removeSynced(serverRooms);
    _folderEdits.removeSynced(serverRooms);
    _pinOverrides.removeWhere((roomId, isPinned) {
      if (_pendingPinRoomIds.contains(roomId)) {
        return false;
      }

      for (final room in serverRooms) {
        if (room.id == roomId) {
          return room.isPinned == isPinned;
        }
      }

      return true;
    });
    _directOverrides.removeWhere((roomId, isDirect) {
      if (_pendingDirectRoomIds.contains(roomId)) {
        return false;
      }

      for (final room in serverRooms) {
        if (room.id == roomId) {
          return room.isDirect == isDirect;
        }
      }

      return true;
    });
    _notificationModeOverrides.removeWhere((roomId, mode) {
      if (_pendingMuteRoomIds.contains(roomId)) {
        return false;
      }

      for (final room in serverRooms) {
        if (room.id == roomId) {
          return room.notificationMode == mode;
        }
      }

      return true;
    });
  }

  List<RoomSummary> _markRoomAsReadLocally(
    List<RoomSummary> rooms,
    String? roomId,
  ) {
    if (roomId == null) {
      return rooms;
    }

    return rooms
        .map(
          (room) => room.id == roomId
              ? room.copyWith(
                  unreadCount: 0,
                  unreadMentionsCount: 0,
                  isMarkedUnread: false,
                )
              : room,
        )
        .toList(growable: false);
  }

  void _openSettings() {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (context) => const SettingsPage()));
  }

  Future<void> _openNewChatActions() async {
    // A bottom sheet spreads across a wide window and runs out of height in
    // a short one, so wide layouts ask in a dialog.
    final action = MediaQuery.widthOf(context) >= kTwoPaneBreakpoint
        ? await showDialog<_NewChatAction>(
            context: context,
            builder: (context) => Dialog(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: const SingleChildScrollView(
                  padding: EdgeInsets.only(top: 16),
                  child: _NewChatActionsSheet(),
                ),
              ),
            ),
          )
        : await showModalBottomSheet<_NewChatAction>(
            context: context,
            showDragHandle: true,
            builder: (context) => const _NewChatActionsSheet(),
          );

    if (!mounted || action == null) {
      return;
    }

    switch (action) {
      case _NewChatAction.discover:
        final opened = await Navigator.of(context).push<Object>(
          MaterialPageRoute(builder: (context) => const DiscoverPage()),
        );
        if (!mounted) {
          return;
        }
        switch (opened) {
          case final SpaceRoom space:
            setState(() => _section = _RoomListSection.spaces);
            _spacesPaneKey.currentState?.showSpace(space);
          case final String roomId:
            await _openJoinedRoom(roomId);
        }
      case _NewChatAction.newDirectChat:
        await _openRoomCreationPage(
          builder: (context) => const NewDirectChatPage(),
        );
      case _NewChatAction.newRoom:
        await _openRoomCreationPage(builder: (context) => const NewRoomPage());
    }
  }

  Future<void> _openRoomCreationPage({required WidgetBuilder builder}) async {
    final roomId = await Navigator.of(context)
        .push<String>(MaterialPageRoute(builder: builder));

    if (!mounted || roomId == null) {
      return;
    }
    await _openJoinedRoom(roomId);
  }

  /// Opens a room the user has just created or joined, which the room list
  /// may not have heard of yet.
  Future<void> _openJoinedRoom(String roomId) async {
    await _refreshRoomList();
    if (!mounted) {
      return;
    }
    final room = _findRoom(roomId);
    if (room == null) {
      return;
    }

    _openRoom(
      room,
      isTwoPane: MediaQuery.widthOf(context) >= kTwoPaneBreakpoint,
    );
  }

  RoomSummary? _findRoom(String roomId) {
    for (final room in _rooms) {
      if (room.id == roomId) {
        return room;
      }
    }
    return null;
  }

  void _handleLeaveRoomResponse(String roomId, {required HubException? error}) {
    if (!mounted) {
      return;
    }

    final success = error == null;
    final wasSelectedRoom = _selectedRoomId == roomId;
    final roomRouteToPop = _leaveRoomRoutesToPop.remove(roomId);
    setState(() {
      _pendingLeaveRoomIds.value = {..._pendingLeaveRoomIds.value}
        ..remove(roomId);
      if (success) {
        _pinOverrides.remove(roomId);
        _pendingPinRoomIds.remove(roomId);
        _directOverrides.remove(roomId);
        _pendingDirectRoomIds.remove(roomId);
        _notificationModeOverrides.remove(roomId);
        _pendingMuteRoomIds.remove(roomId);
        _markedUnreadOverrides.remove(roomId);
        _pendingMarkUnreadRoomIds.remove(roomId);
        _folderEdits.forget(roomId);
        if (wasSelectedRoom) {
          _selectedRoomId = null;
          _showSelectedRoomInlineInSinglePane = false;
        }
        _serverRooms = _serverRooms
            .where((room) => room.id != roomId)
            .toList(growable: false);
        _rooms = _rooms
            .where((room) => room.id != roomId)
            .toList(growable: false);
        _filteredRooms = _filterRooms(_searchQuery);
      }
    });

    if (success) {
      if (wasSelectedRoom) {
        _notificationCoordinator?.setActiveRoom(null);
      }
      // Whatever was opened on top of the room stays; the room page is
      // only closed while it is the one showing. It no longer guards
      // anything worth keeping, so it is popped outright.
      if (roomRouteToPop != null && roomRouteToPop.isCurrent) {
        Navigator.of(context).pop();
      }
      return;
    }

    showHubErrorSnackBar(
      context,
      context.l10n.roomListLeaveRoomFailed,
      error,
      kind: ErrorVisibility.essential,
    );
  }

  void _handleInviteActionResponse({
    required String roomId,
    required HubException? error,
    required _FailureMessage failureMessage,
  }) {
    if (!mounted) {
      return;
    }

    setState(() {
      _pendingInviteRoomIds.remove(roomId);
    });

    if (error == null) {
      return;
    }

    showHubErrorSnackBar(
      context,
      failureMessage(context.l10n),
      error,
      kind: ErrorVisibility.essential,
    );
  }

  void _handleSetRoomPinnedResponse(
    String roomId, {
    required HubException? error,
  }) {
    if (!mounted) {
      return;
    }

    final success = error == null;
    setState(() {
      _pendingPinRoomIds.remove(roomId);
      if (success) {
        _removeSyncedOverrides(_serverRooms);
      } else {
        _pinOverrides.remove(roomId);
      }
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });

    if (success) {
      return;
    }

    showHubErrorSnackBar(context, context.l10n.roomListPinFailed, error);
  }

  /// Rebuilds happen on every hover, selection and sync tick, but the room
  /// lists are only ever replaced, never mutated in place, so each new list
  /// needs sorting just once.
  List<RoomSummary> _sortedRoomsOf(List<RoomSummary> rooms) {
    if (!identical(rooms, _sortedRoomsSource)) {
      _sortedRoomsSource = rooms;
      _sortedRooms = _sortRooms(rooms);
    }
    return _sortedRooms;
  }

  List<RoomSummary> _sortRooms(List<RoomSummary> rooms) {
    final invited = rooms.where((room) => room.isInvited).toList();
    final pinned = rooms
        .where((room) => !room.isInvited && room.isPinned)
        .toList();
    final unpinned = rooms
        .where((room) => !room.isInvited && !room.isPinned)
        .toList();

    int compareByLastMessage(RoomSummary a, RoomSummary b) {
      final aTime = a.lastMessage?.timestamp ?? DateTime(1970);
      final bTime = b.lastMessage?.timestamp ?? DateTime(1970);
      return bTime.compareTo(aTime);
    }

    invited.sort(compareByLastMessage);
    pinned.sort((a, b) => compareFavourites(a, b, compareByLastMessage));
    unpinned.sort(compareByLastMessage);

    return [...invited, ...pinned, ...unpinned];
  }

  static bool _isFavouriteRow(RoomSummary room) =>
      !room.isInvited && room.isPinned;

  /// Where the favourites are among [rows] when they can be reordered: only
  /// while every room is listed, as their order is among all of them, and
  /// only once there are two to put in order. They follow the invites.
  ({int start, int end})? _reorderableFavouritesRange(List<RoomSummary> rows) {
    if (_filter != RoomListFilter.all ||
        _shownFolder != null ||
        _searchQuery.trim().isNotEmpty) {
      return null;
    }
    final start = rows.indexWhere(_isFavouriteRow);
    if (start < 0) {
      return null;
    }
    var end = start;
    while (end < rows.length && _isFavouriteRow(rows[end])) {
      end++;
    }
    return end - start > 1 ? (start: start, end: end) : null;
  }

  void _startFavouriteDrag(List<RoomSummary> rows, int index) {
    final drag = ++_favouriteDrag;
    setState(() {
      _roomsWhileDragging = rows;
      _dragStartIndex = index;
    });
    // The lifted row shows up in the next frame unless the drag ended before.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_favouriteDragShown != drag) {
        _endFavouriteDragOf(drag);
      }
    });
  }

  /// The list ends every drag, dropped, cancelled or cut short by the list
  /// going away, by taking its lifted row off the screen; only a drop is
  /// reported, so the rows are let go of here too.
  void _handleFavouriteDragProxyGone(int drag) {
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _endFavouriteDragOf(drag),
    );
  }

  void _endFavouriteDragOf(int drag) {
    if (mounted && drag == _favouriteDrag && _roomsWhileDragging != null) {
      setState(_endFavouriteDrag);
    }
  }

  void _endFavouriteDrag() {
    _roomsWhileDragging = null;
    _dragStartIndex = null;
  }

  /// [from] and [to] index [favourites], [to] counted with the row taken out.
  void _dropFavourite(List<RoomSummary> favourites, int from, int to) {
    setState(_endFavouriteDrag);
    _moveFavourite(favourites, from, to);
  }

  /// Moves a favourite one place up ([offset] -1) or down (1) from the
  /// keyboard.
  void _moveFavouriteBy(String roomId, int offset) {
    if (_roomsWhileDragging != null) {
      return;
    }
    final favourites = _sortedRoomsOf(_filteredRooms)
        .where(_isFavouriteRow)
        .toList();
    final from = favourites.indexWhere((room) => room.id == roomId);
    final to = from + offset;
    if (from < 0 || to < 0 || to >= favourites.length) {
      return;
    }
    _moveFavourite(favourites, from, to);
  }

  void _moveFavourite(List<RoomSummary> favourites, int from, int to) {
    if (from == to) {
      return;
    }
    final orders = favouriteOrderWrites(favourites, from, to);
    if (orders.isEmpty) {
      return;
    }
    setState(() {
      _favouriteOrders.move(orders, _serverRooms);
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
  }

  void _handleFavouriteOrdersWritten(HubException? error) {
    if (!mounted) {
      return;
    }
    setState(() {
      _favouriteOrders.removeSynced(_serverRooms);
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    if (error != null) {
      showHubErrorSnackBar(context, context.l10n.roomListReorderFailed, error);
    }
  }

  /// The chats that can go in a folder, in the order the list shows them.
  List<RoomSummary> get _folderCandidates => _sortRooms(
    _rooms.where((room) => _isListed(room) && !room.isInvited).toList(),
  );

  List<String> get _folderNames => [
    for (final folder in _roomFolders) folder.name,
  ];

  Future<void> _editRoomFolders(String roomId) async {
    final room = _findRoom(roomId);
    if (room == null) {
      return;
    }
    final folders = await showRoomFoldersDialog(
      context,
      room: room,
      folders: _folderNames,
    );
    if (!mounted || folders == null) {
      return;
    }
    final chosen = folders.toSet();
    final shown = room.folders.toSet();
    final change = RoomFolderChange(
      added: chosen.difference(shown),
      removed: shown.difference(chosen),
    );
    if (change.added.isEmpty && change.removed.isEmpty) {
      return;
    }
    final error = await _writeFolders(
      {roomId: change},
      () => Hub.setRoomFolders(
        roomId,
        added: change.added.toList(),
        removed: change.removed.toList(),
      ),
    );
    if (mounted && error != null) {
      showHubErrorSnackBar(
        context,
        context.l10n.roomListFolderSaveFailed,
        error,
      );
    }
  }

  /// Creates a folder when [folderName] is null, else edits that folder.
  Future<void> _openFolderEditor(String? folderName) async {
    final interrupted = folderName == null
        ? null
        : await _interruptedFolderSave(folderName);
    if (!mounted) {
      return;
    }
    await showRoomFolderEditor(
      context,
      folderName: folderName,
      rooms: _folderCandidates,
      folderNames: _folderNames,
      interrupted: interrupted,
      onSave: (save) => _saveFolder(folderName, save),
      onDelete: () {
        if (folderName != null) {
          unawaited(_deleteFolder(folderName, confirmed: true));
        }
      },
    );
  }

  /// Nothing to carry on with is the likely answer, and also all that can be
  /// said when asking fails: the editor then opens as usual.
  Future<InterruptedRoomFolderSave?> _interruptedFolderSave(String name) async {
    try {
      return await Hub.interruptedRoomFolderSave(name);
    } on HubException {
      return null;
    }
  }

  /// The folder saved is shown, so the user sees what it now holds; a failed
  /// save goes back to what was shown and leaves telling why to the editor.
  Future<HubException?> _saveFolder(
    String? previousName,
    RoomFolderSave save,
  ) async {
    final previousFolder = _folder;
    final previousFilter = _filter;
    _folder = save.name;
    _filter = RoomListFilter.all;
    final error = await _writeFolders(
      roomFolderChanges(
        _rooms,
        previousName: previousName,
        name: save.name,
        addedRoomIds: save.addedRoomIds,
        removedRoomIds: save.removedRoomIds,
      ),
      () => Hub.saveRoomFolder(
        previousName: previousName,
        name: save.name,
        addedRoomIds: save.addedRoomIds.toList(),
        removedRoomIds: save.removedRoomIds.toList(),
      ),
    );
    if (mounted && error != null) {
      setState(() {
        _folder = previousFolder;
        _filter = previousFilter;
        _filteredRooms = _filterRooms(_searchQuery);
      });
    }
    return error;
  }

  Future<void> _deleteFolder(String name, {bool confirmed = false}) async {
    if (!confirmed && !await confirmDeleteRoomFolder(context, name)) {
      return;
    }
    if (!mounted) {
      return;
    }
    if (_folder == name) {
      _folder = null;
    }
    final error = await _writeFolders(
      roomFolderChanges(_rooms, previousName: name),
      () => Hub.deleteRoomFolder(name),
    );
    if (mounted && error != null) {
      showHubErrorSnackBar(
        context,
        context.l10n.roomListFolderDeleteFailed,
        error,
      );
    }
  }

  /// Shows [changes] until [write] has stored them and sync brought them
  /// back, or until it failed, resolving to why.
  Future<HubException?> _writeFolders(
    Map<String, RoomFolderChange> changes,
    Future<void> Function() write,
  ) async {
    late final int edit;
    setState(() {
      edit = _folderEdits.begin(changes);
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    HubException? error;
    try {
      await write();
    } on HubException catch (exception) {
      error = exception;
    }
    if (mounted) {
      setState(() {
        _folderEdits.finish(edit, failed: error != null);
        _removeSyncedOverrides(_serverRooms);
        _rooms = _applyRoomOverrides(_serverRooms);
        _filteredRooms = _filterRooms(_searchQuery);
      });
    }
    return error;
  }

  Future<void> _togglePin(String roomId) async {
    if (_pendingPinRoomIds.contains(roomId)) {
      return;
    }

    final index = _rooms.indexWhere((room) => room.id == roomId);
    if (index == -1) {
      return;
    }

    final isPinned = !_rooms[index].isPinned;
    setState(() {
      _pendingPinRoomIds.add(roomId);
      _pinOverrides[roomId] = isPinned;
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    HubException? error;
    try {
      await Hub.setRoomPinned(roomId, isPinned);
    } on HubException catch (exception) {
      error = exception;
    }
    _handleSetRoomPinnedResponse(roomId, error: error);
  }

  Future<void> _toggleDirect(String roomId) async {
    if (_pendingDirectRoomIds.contains(roomId)) {
      return;
    }

    final index = _rooms.indexWhere((room) => room.id == roomId);
    if (index == -1) {
      return;
    }

    final isDirect = !_rooms[index].isDirect;
    setState(() {
      _pendingDirectRoomIds.add(roomId);
      _directOverrides[roomId] = isDirect;
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    HubException? error;
    try {
      await Hub.setRoomDirect(roomId, isDirect);
    } on HubException catch (exception) {
      error = exception;
    }
    _handleSetRoomDirectResponse(roomId, error: error);
  }

  void _handleSetRoomDirectResponse(
    String roomId, {
    required HubException? error,
  }) {
    if (!mounted) {
      return;
    }

    final success = error == null;
    setState(() {
      _pendingDirectRoomIds.remove(roomId);
      if (success) {
        _removeSyncedOverrides(_serverRooms);
      } else {
        _directOverrides.remove(roomId);
      }
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });

    if (success) {
      return;
    }

    showHubErrorSnackBar(context, context.l10n.roomListDirectFlagFailed, error);
  }

  /// Muting from the list only quiets a room to mentions; silencing it fully
  /// is a deliberate choice left to the room details page.
  Future<void> _toggleMute(String roomId) async {
    if (_pendingMuteRoomIds.contains(roomId)) {
      return;
    }

    final index = _rooms.indexWhere((room) => room.id == roomId);
    if (index == -1) {
      return;
    }

    final mode =
        _rooms[index].notificationMode == RoomNotificationMode.allMessages
        ? RoomNotificationMode.mentionsOnly
        : RoomNotificationMode.allMessages;
    setState(() {
      _pendingMuteRoomIds.add(roomId);
      _notificationModeOverrides[roomId] = mode;
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    HubException? error;
    try {
      await Hub.setRoomNotificationMode(roomId, mode);
    } on HubException catch (exception) {
      error = exception;
    }
    _handleSetRoomMuteResponse(roomId, error: error);
  }

  /// The reverted marker and menu label already show a failure, so the
  /// snackbar only appears with more error messages turned on.
  void _handleSetRoomMuteResponse(
    String roomId, {
    required HubException? error,
  }) {
    if (!mounted) {
      return;
    }

    final success = error == null;
    setState(() {
      _pendingMuteRoomIds.remove(roomId);
      if (success) {
        _removeSyncedOverrides(_serverRooms);
      } else {
        _notificationModeOverrides.remove(roomId);
      }
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });

    if (success) {
      return;
    }

    showHubErrorSnackBar(
      context,
      context.l10n.roomNotificationModeSaveFailed,
      error,
    );
  }

  /// Only flips the room's own mark; its unread counts and read receipts stay
  /// as they are.
  Future<void> _toggleMarkedUnread(String roomId) async {
    if (_pendingMarkUnreadRoomIds.contains(roomId)) {
      return;
    }

    final index = _rooms.indexWhere((room) => room.id == roomId);
    if (index == -1) {
      return;
    }

    final isMarkedUnread = !_rooms[index].isMarkedUnread;
    setState(() {
      _pendingMarkUnreadRoomIds.add(roomId);
      _markedUnreadOverrides[roomId] = isMarkedUnread;
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    HubException? error;
    try {
      await Hub.setRoomMarkedUnread(roomId, isMarkedUnread);
    } on HubException catch (exception) {
      error = exception;
    }
    _handleSetRoomMarkedUnreadResponse(roomId, error: error);
  }

  /// The reverted dot and menu label already show a failure, so the snackbar
  /// only appears with more error messages turned on.
  void _handleSetRoomMarkedUnreadResponse(
    String roomId, {
    required HubException? error,
  }) {
    if (!mounted) {
      return;
    }

    setState(() {
      _pendingMarkUnreadRoomIds.remove(roomId);
      // The hub only answers once the synced flag shows the write, so the
      // server's value takes over even if a later write or another device
      // changed it in the meantime.
      _markedUnreadOverrides.remove(roomId);
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });

    if (error == null) {
      return;
    }

    showHubErrorSnackBar(context, context.l10n.roomListMarkUnreadFailed, error);
  }

  /// Opening the room clears its mark on the server directly: the chat sends
  /// no read receipt, which clears it too, while its timeline is empty. A
  /// failure is not shown: the room keeps its mark and shows it again once
  /// it is closed.
  Future<void> _clearMarkedUnreadOnOpen(String roomId) async {
    try {
      await Hub.setRoomMarkedUnread(roomId, false);
    } on HubException {
      return;
    }
  }
}

// =============================================================================
// Private widgets
// =============================================================================

typedef _FailureMessage = String Function(AppLocalizations l10n);

enum _NewChatAction { discover, newDirectChat, newRoom }

/// Provides the page's shortcut actions and keeps focus inside them.
///
/// Initially nothing is focused, and a focused widget that goes away hands
/// focus back to its enclosing scope. Without a scope of its own that would be
/// the route's, which sits above these actions, and every shortcut would stop
/// working until something on the page was clicked.
class _ShortcutScope extends StatelessWidget {
  final Map<Type, Action<Intent>> actions;
  final Widget child;

  const _ShortcutScope({required this.actions, required this.child});

  @override
  Widget build(BuildContext context) {
    return Actions(
      actions: actions,
      child: FocusScope(autofocus: true, child: child),
    );
  }
}

/// The ways to start a new conversation, offered in a bottom sheet or, on
/// wide layouts, a dialog.
class _NewChatActionsSheet extends StatelessWidget {
  const _NewChatActionsSheet();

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
                  l10n.roomListNewChat,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.explore_outlined),
              title: Text(l10n.roomListDiscover),
              subtitle: Text(l10n.roomListDiscoverSubtitle),
              onTap: () => Navigator.of(context).pop(_NewChatAction.discover),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.person_add_outlined),
              title: Text(l10n.roomListDirectChat),
              subtitle: Text(l10n.roomListDirectChatSubtitle),
              onTap: () =>
                  Navigator.of(context).pop(_NewChatAction.newDirectChat),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.group_add_outlined),
              title: Text(l10n.roomListNewRoom),
              subtitle: Text(l10n.roomListNewRoomSubtitle),
              onTap: () => Navigator.of(context).pop(_NewChatAction.newRoom),
            ),
          ],
        ),
      ),
    );
  }
}

enum _RoomListSection { chats, spaces }

/// Navigation icon of the Chats destination, badged with the chats that hold
/// unread messages or a pending invite.
class _ChatsIcon extends StatelessWidget {
  final int waitingCount;
  final bool isSelected;

  const _ChatsIcon({required this.waitingCount, this.isSelected = false});

  @override
  Widget build(BuildContext context) {
    return Badge.count(
      count: waitingCount,
      isLabelVisible: waitingCount > 0,
      child: Icon(isSelected ? Icons.chat_bubble : Icons.chat_bubble_outline),
    );
  }
}

/// Navigation icon of the Spaces destination, badged with pending invites.
class _SpacesIcon extends StatelessWidget {
  final int inviteCount;
  final bool isSelected;

  const _SpacesIcon({required this.inviteCount, this.isSelected = false});

  @override
  Widget build(BuildContext context) {
    return Badge(
      isLabelVisible: inviteCount > 0,
      label: Text('$inviteCount'),
      child: Icon(isSelected ? Icons.workspaces : Icons.workspaces_outline),
    );
  }
}

/// Reports a room tile that leaves the list while it holds focus, which would
/// otherwise drop focus back to the top of the page and lose the keyboard
/// user's place in the list.
class _RoomTileFocusHandoff extends StatefulWidget {
  final String roomId;
  final int index;
  final Map<String, FocusNode> focusNodes;
  final void Function(String roomId, int index) onRemovedWhileFocused;
  final Widget child;

  const _RoomTileFocusHandoff({
    super.key,
    required this.roomId,
    required this.index,
    required this.focusNodes,
    required this.onRemovedWhileFocused,
    required this.child,
  });

  @override
  State<_RoomTileFocusHandoff> createState() => _RoomTileFocusHandoffState();
}

class _RoomTileFocusHandoffState extends State<_RoomTileFocusHandoff> {
  final _focusNode = FocusNode(canRequestFocus: false, skipTraversal: true);

  @override
  void initState() {
    super.initState();
    widget.focusNodes[widget.roomId] = _focusNode;
  }

  @override
  void deactivate() {
    if (_focusNode.hasFocus) {
      widget.onRemovedWhileFocused(widget.roomId, widget.index);
    }
    super.deactivate();
  }

  @override
  void dispose() {
    if (widget.focusNodes[widget.roomId] == _focusNode) {
      widget.focusNodes.remove(widget.roomId);
    }
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Focus(focusNode: _focusNode, child: widget.child);
}

class _SelectableRoomTile extends StatelessWidget {
  final RoomSummary room;
  final bool isSelected;
  final VoidCallback onPinToggle;
  final VoidCallback? onDirectToggle;
  final VoidCallback? onTap;
  final VoidCallback? onAcceptInvite;
  final VoidCallback? onRejectInvite;
  final VoidCallback? onDeclineAndBlockInvite;
  final VoidCallback? onLeaveRoom;
  final VoidCallback? onReportRoom;
  final VoidCallback? onMuteToggle;
  final VoidCallback? onMarkUnreadToggle;
  final VoidCallback? onEditFolders;
  final bool isInviteActionPending;
  final bool isLeaveRoomPending;
  final bool isPinActionPending;
  final bool isDirectActionPending;
  final bool isMuteActionPending;
  final bool isMarkUnreadActionPending;
  final int? reorderIndex;

  const _SelectableRoomTile({
    required this.room,
    required this.isSelected,
    this.reorderIndex,
    required this.onPinToggle,
    this.onDirectToggle,
    this.onTap,
    this.onAcceptInvite,
    this.onRejectInvite,
    this.onDeclineAndBlockInvite,
    this.onLeaveRoom,
    this.onReportRoom,
    this.onMuteToggle,
    this.onMarkUnreadToggle,
    this.onEditFolders,
    required this.isInviteActionPending,
    required this.isLeaveRoomPending,
    required this.isPinActionPending,
    required this.isDirectActionPending,
    required this.isMuteActionPending,
    required this.isMarkUnreadActionPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isHighlighted = isSelected && !room.isInvited;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        decoration: ShapeDecoration(
          // The open room takes the detail pane's surface so it reads as
          // connected to it; tonal containers would hide fallback avatars.
          color: isHighlighted
              ? colorScheme.surface
              : colorScheme.surface.withValues(alpha: 0),
          shape: roomTileShape,
        ),
        child: RoomTile(
          room: room,
          onPinToggle: onPinToggle,
          onDirectToggle: onDirectToggle,
          onTap: onTap,
          onAcceptInvite: onAcceptInvite,
          onRejectInvite: onRejectInvite,
          onDeclineAndBlockInvite: onDeclineAndBlockInvite,
          onLeaveRoom: onLeaveRoom,
          onReportRoom: onReportRoom,
          onMuteToggle: onMuteToggle,
          onMarkUnreadToggle: onMarkUnreadToggle,
          onEditFolders: onEditFolders,
          isInviteActionPending: isInviteActionPending,
          isLeaveRoomPending: isLeaveRoomPending,
          isPinActionPending: isPinActionPending,
          isDirectActionPending: isDirectActionPending,
          isMuteActionPending: isMuteActionPending,
          isMarkUnreadActionPending: isMarkUnreadActionPending,
          reorderIndex: reorderIndex,
        ),
      ),
    );
  }
}

/// Moves a favourite one place up or down with Ctrl+Shift+arrow (⌘⇧ on
/// Apple platforms) while its row has focus. Screen readers get the same
/// from the reorderable list's own actions.
class _FavouriteMoveShortcuts extends StatelessWidget {
  final TargetPlatform platform;
  final ValueChanged<int> onMove;
  final Widget child;

  const _FavouriteMoveShortcuts({
    super.key,
    required this.platform,
    required this.onMove,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        primaryShortcut(
          LogicalKeyboardKey.arrowUp,
          platform,
          shift: true,
        ): () =>
            onMove(-1),
        primaryShortcut(
          LogicalKeyboardKey.arrowDown,
          platform,
          shift: true,
        ): () =>
            onMove(1),
      },
      child: child,
    );
  }
}

/// A lifted favourite, raised above the list while it is dragged.
///
/// It is on screen exactly as long as the drag, so it reports when it shows
/// up and when it goes.
class _FavouriteDragProxy extends StatefulWidget {
  final RoomSummary room;
  final Animation<double> lift;
  final VoidCallback onShown;
  final VoidCallback onGone;

  const _FavouriteDragProxy({
    required this.room,
    required this.lift,
    required this.onShown,
    required this.onGone,
  });

  @override
  State<_FavouriteDragProxy> createState() => _FavouriteDragProxyState();
}

class _FavouriteDragProxyState extends State<_FavouriteDragProxy> {
  @override
  void initState() {
    super.initState();
    widget.onShown();
  }

  @override
  void dispose() {
    widget.onGone();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: widget.lift,
      builder: (context, child) => Material(
        color: colorScheme.surfaceContainerHigh,
        elevation: Curves.easeOut.transform(widget.lift.value) * 6,
        shape: roomTileShape,
        child: child,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: RoomTile(room: widget.room, onPinToggle: () {}),
      ),
    );
  }
}

class _RoomListHeader extends StatelessWidget {
  final VoidCallback onOpenSettings;

  const _RoomListHeader({required this.onOpenSettings});

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: SafeArea(
        bottom: false,
        child: Container(
          height: kToolbarHeight,
          padding: const EdgeInsetsDirectional.only(start: 16, end: 4),
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: SyncStatusTitle(
                    style: Theme.of(context).textTheme.titleLarge
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              const TransfersButton(),
              IconButton(
                tooltip: context.l10n.settingsTitle,
                icon: const Icon(Icons.settings),
                onPressed: onOpenSettings,
              ),
              const AccountSwitcherButton(),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatPlaceholder extends StatelessWidget {
  const _ChatPlaceholder();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colorScheme.secondaryContainer,
                  shape: BoxShape.circle,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Icon(
                    Icons.forum_outlined,
                    size: 48,
                    color: colorScheme.onSecondaryContainer,
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Text(
                context.l10n.roomListSelectRoomTitle,
                style: Theme.of(context).textTheme.headlineSmall
                    ?.copyWith(fontWeight: FontWeight.w600),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              Text(
                context.l10n.roomListSelectRoomMessage,
                style: Theme.of(context).textTheme.bodyLarge
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.chat_bubble_outline,
            size: 64,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 16),
          Text(
            context.l10n.roomListEmptyTitle,
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            context.l10n.roomListEmptyMessage,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _NoSearchResultsState extends StatelessWidget {
  final String query;
  final RoomListFilter filter;
  final String? folder;

  const _NoSearchResultsState({
    required this.query,
    required this.filter,
    this.folder,
  });

  String _title(AppLocalizations l10n, String trimmedQuery) {
    if (trimmedQuery.isNotEmpty) {
      return l10n.roomListNoResultsForQuery(trimmedQuery);
    }
    if (folder != null) {
      return l10n.roomListFolderEmpty;
    }
    return switch (filter) {
      RoomListFilter.all => l10n.roomListNoResults,
      RoomListFilter.unread => l10n.roomListFilterNoUnread,
      RoomListFilter.mentions => l10n.roomListFilterNoMentions,
      RoomListFilter.direct => l10n.roomListFilterNoDirect,
    };
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final trimmedQuery = query.trim();

    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.search_off, size: 64, color: colorScheme.onSurfaceVariant),
          const SizedBox(height: 16),
          Text(
            _title(context.l10n, trimmedQuery),
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(color: colorScheme.onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            filter == RoomListFilter.all && folder == null
                ? context.l10n.roomListNoResultsHint
                : context.l10n.roomListFilterEmptyHint,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: colorScheme.onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}
