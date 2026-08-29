import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/new_direct_chat_page.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

/// The main room list entry page with responsive single-pane and two-pane modes.
///
/// This page keeps two-pane selection state locally while using real navigation
/// routes for narrow-screen chat pages. That lets Android predictive back pop a
/// chat route normally, while resize transitions can still restore the selected
/// room inside the two-pane layout.
class RoomListPage extends StatefulWidget {
  const RoomListPage({this.pendingOpenRoomIdListenable, super.key});

  final ValueNotifier<String?>? pendingOpenRoomIdListenable;

  @override
  State<RoomListPage> createState() => _RoomListPageState();
}

class _RoomListPageState extends State<RoomListPage> {
  static const int _leftPaneFlex = 32;
  static const int _rightPaneFlex = 68;
  static const ScrollPhysics _roomListScrollPhysics = BouncingScrollPhysics(
    parent: AlwaysScrollableScrollPhysics(),
  );

  late final ScrollController _roomListScrollController;
  late final StreamSubscription _roomListSubscription;
  late final StreamSubscription _roomSummaryUpdateSubscription;
  late final StreamSubscription _acceptInviteSubscription;
  late final StreamSubscription _rejectInviteSubscription;
  late final StreamSubscription _leaveRoomSubscription;
  late final StreamSubscription _setRoomPinnedSubscription;
  List<RoomSummary> _serverRooms = [];
  List<RoomSummary> _rooms = [];
  List<RoomSummary> _filteredRooms = [];
  final Set<String> _pendingInviteRoomIds = <String>{};
  final Set<String> _pendingLeaveRoomIds = <String>{};
  final Set<String> _pendingPinRoomIds = <String>{};
  final Set<String> _leaveRoomRoutePopIds = <String>{};
  final Map<String, bool> _pinOverrides = <String, bool>{};
  final Map<String, GlobalKey> _responsiveChatRoomKeys = <String, GlobalKey>{};
  String _searchQuery = '';
  String? _selectedRoomId;
  String? _activeRoomRouteId;
  String? _roomRoutePopKeepsSelectionId;
  bool? _wasTwoPane;
  bool _showSelectedRoomInlineInSinglePane = false;
  bool _isLoading = true;
  NotificationCoordinator? _notificationCoordinator;

  @override
  void initState() {
    super.initState();
    _roomListScrollController = ScrollController();
    widget.pendingOpenRoomIdListenable?.addListener(_handlePendingOpenRoom);
    _roomListSubscription = RoomListResponse.rustSignalStream.listen((
      signalPack,
    ) {
      if (!mounted) {
        return;
      }

      final serverRooms = signalPack.message.toUiModels();
      setState(() {
        _isLoading = false;
        _serverRooms = serverRooms;
        _removeSyncedPinOverrides(serverRooms);
        _rooms = _applyRoomOverrides(serverRooms);
        _filteredRooms = _filterRooms(_searchQuery);
        if (_selectedRoomId != null &&
            !_rooms.any((room) => room.id == _selectedRoomId)) {
          _selectedRoomId = null;
          _notificationCoordinator?.setActiveRoom(null);
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _handlePendingOpenRoom();
        }
      });
    });
    _roomSummaryUpdateSubscription = RoomSummaryUpdateResponse.rustSignalStream
        .listen((signalPack) {
          if (!mounted) {
            return;
          }
          _applyRoomSummaryUpdate(signalPack.message.room.toUiModel());
        });
    _acceptInviteSubscription = AcceptRoomInviteResponse.rustSignalStream
        .listen(
          (signalPack) => _handleAcceptInviteResponse(signalPack.message),
        );
    _rejectInviteSubscription = RejectRoomInviteResponse.rustSignalStream
        .listen(
          (signalPack) => _handleRejectInviteResponse(signalPack.message),
        );
    _leaveRoomSubscription = LeaveRoomResponse.rustSignalStream.listen(
      (signalPack) => _handleLeaveRoomResponse(signalPack.message),
    );
    _setRoomPinnedSubscription = SetRoomPinnedResponse.rustSignalStream.listen(
      (signalPack) => _handleSetRoomPinnedResponse(signalPack.message),
    );
    RequestRoomList().sendSignalToRust();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _notificationCoordinator = NotificationCoordinatorScope.of(context);
    _notificationCoordinator?.setActiveRoom(_selectedRoomId);
  }

  @override
  void dispose() {
    widget.pendingOpenRoomIdListenable?.removeListener(_handlePendingOpenRoom);
    _notificationCoordinator?.setActiveRoom(null);
    _acceptInviteSubscription.cancel();
    _rejectInviteSubscription.cancel();
    _leaveRoomSubscription.cancel();
    _setRoomPinnedSubscription.cancel();
    _roomSummaryUpdateSubscription.cancel();
    _roomListSubscription.cancel();
    _roomListScrollController.dispose();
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
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final isTwoPane = MediaQuery.widthOf(context) >= kTwoPaneBreakpoint;
    final wasTwoPane = _wasTwoPane;
    _wasTwoPane = isTwoPane;

    if (isTwoPane) {
      _showSelectedRoomInlineInSinglePane = false;
    } else if (_selectedRoomId == null) {
      _showSelectedRoomInlineInSinglePane = false;
    } else if (wasTwoPane == true) {
      _showSelectedRoomInlineInSinglePane = true;
    }

    return isTwoPane ? _buildTwoPaneLayout() : _buildSinglePaneLayout();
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
        key: _responsiveChatRoomKeyFor(selectedRoom.id),
        roomId: selectedRoom.id,
        roomName: selectedRoom.name,
        onBack: _closeSinglePaneInlineRoom,
        onLeaveRoom: () => _leaveRoom(selectedRoom),
        isLeaveRoomPending: _pendingLeaveRoomIds.contains(selectedRoom.id),
      ),
    );
  }

  Widget _buildSinglePaneList() {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Chats'),
        backgroundColor: colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            onPressed: _openSettings,
          ),
        ],
      ),
      body: Column(
        children: [
          RoomSearchBar(onChanged: _onSearchChanged),
          Expanded(child: _buildRoomListBody(isTwoPane: false)),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: null,
        onPressed: _openNewChatActions,
        icon: const Icon(Icons.add),
        label: const Text('New Chat'),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Two-pane layout: room list on the left, chat detail on the right.
  // ---------------------------------------------------------------------------

  Widget _buildTwoPaneLayout() {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      body: Row(
        children: [
          Expanded(
            flex: _leftPaneFlex,
            child: Stack(
              children: [
                Column(
                  children: [
                    _RoomListHeader(onOpenSettings: _openSettings),
                    RoomSearchBar(onChanged: _onSearchChanged),
                    Expanded(child: _buildRoomListBody(isTwoPane: true)),
                  ],
                ),
                PositionedDirectional(
                  end: 16,
                  bottom: 16,
                  child: FloatingActionButton.extended(
                    heroTag: null,
                    onPressed: _openNewChatActions,
                    icon: const Icon(Icons.add),
                    label: const Text('New Chat'),
                  ),
                ),
              ],
            ),
          ),
          VerticalDivider(
            width: 1,
            thickness: 1,
            color: colorScheme.outlineVariant,
          ),
          Expanded(flex: _rightPaneFlex, child: _buildDetailPane()),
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
      key: _responsiveChatRoomKeyFor(selectedRoom.id),
      roomId: selectedRoom.id,
      roomName: selectedRoom.name,
      onLeaveRoom: () => _leaveRoom(selectedRoom),
      isLeaveRoomPending: _pendingLeaveRoomIds.contains(selectedRoom.id),
    );
  }

  // ---------------------------------------------------------------------------
  // Shared helpers
  // ---------------------------------------------------------------------------

  Widget _buildRoomListBody({required bool isTwoPane}) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_rooms.isEmpty) {
      return const _EmptyState();
    }

    if (_filteredRooms.isEmpty) {
      return _NoSearchResultsState(query: _searchQuery);
    }

    return _buildRoomList(isTwoPane: isTwoPane);
  }

  Widget _buildRoomList({required bool isTwoPane}) {
    final sortedRooms = _sortRooms(_filteredRooms);

    return ListView.builder(
      controller: _roomListScrollController,
      physics: _roomListScrollPhysics,
      itemCount: sortedRooms.length,
      itemBuilder: (context, index) {
        final room = sortedRooms[index];

        return _SelectableRoomTile(
          key: ValueKey(room.id),
          room: room,
          isSelected: isTwoPane && room.id == _selectedRoomId,
          onPinToggle: () => _togglePin(room.id),
          onTap: room.isInvited
              ? null
              : () => _openRoom(room, isTwoPane: isTwoPane),
          onAcceptInvite: room.isInvited ? () => _acceptInvite(room.id) : null,
          onRejectInvite: room.isInvited ? () => _rejectInvite(room.id) : null,
          onLeaveRoom: room.isInvited ? null : () => _leaveRoom(room),
          isInviteActionPending: _pendingInviteRoomIds.contains(room.id),
          isLeaveRoomPending: _pendingLeaveRoomIds.contains(room.id),
          isPinActionPending: _pendingPinRoomIds.contains(room.id),
        );
      },
    );
  }

  void _acceptInvite(String roomId) {
    if (_pendingInviteRoomIds.contains(roomId)) {
      return;
    }

    setState(() {
      _pendingInviteRoomIds.add(roomId);
    });
    AcceptRoomInviteRequest(roomId: roomId).sendSignalToRust();
  }

  void _rejectInvite(String roomId) {
    if (_pendingInviteRoomIds.contains(roomId)) {
      return;
    }

    setState(() {
      _pendingInviteRoomIds.add(roomId);
    });
    RejectRoomInviteRequest(roomId: roomId).sendSignalToRust();
  }

  Future<void> _leaveRoom(
    RoomSummary room, {
    bool popRoomRouteOnSuccess = false,
  }) async {
    if (_pendingLeaveRoomIds.contains(room.id)) {
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Leave room?'),
        content: Text('You will stop receiving messages from ${room.name}.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Leave'),
          ),
        ],
      ),
    );

    if (!mounted || confirmed != true) {
      return;
    }

    setState(() {
      _pendingLeaveRoomIds.add(room.id);
      if (popRoomRouteOnSuccess) {
        _leaveRoomRoutePopIds.add(room.id);
      }
    });
    LeaveRoomRequest(roomId: room.id).sendSignalToRust();
  }

  GlobalKey _responsiveChatRoomKeyFor(String roomId) {
    return _responsiveChatRoomKeys.putIfAbsent(roomId, () => GlobalKey());
  }

  void _openRoom(RoomSummary room, {required bool isTwoPane}) {
    setState(() {
      _selectedRoomId = room.id;
      _rooms = _markRoomAsReadLocally(_rooms, room.id);
      _filteredRooms = _filterRooms(_searchQuery);
    });
    _notificationCoordinator?.setActiveRoom(room.id);

    if (isTwoPane) {
      return;
    }

    _pushRoomRoute(room);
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

    widget.pendingOpenRoomIdListenable?.value = null;

    RoomSummary? room;
    for (final candidate in _rooms) {
      if (candidate.id == roomId) {
        room = candidate;
        break;
      }
    }
    room ??= RoomSummary(id: roomId, name: roomId);

    final isTwoPane = MediaQuery.widthOf(context) >= kTwoPaneBreakpoint;
    if (_selectedRoomId == roomId) {
      _notificationCoordinator?.setActiveRoom(roomId);
      if (!isTwoPane && _activeRoomRouteId == null) {
        _pushRoomRoute(room);
      }
      return;
    }

    _openRoom(room, isTwoPane: isTwoPane);
  }

  void _pushRoomRoute(RoomSummary room) {
    if (_activeRoomRouteId != null) {
      return;
    }

    _activeRoomRouteId = room.id;
    unawaited(
      Navigator.of(context)
          .push(
            MaterialPageRoute(
              builder: (routeContext) => ChatRoomPage(
                roomId: room.id,
                roomName: room.name,
                onBack: () => Navigator.of(routeContext).pop(),
                onEnterTwoPane: () =>
                    _moveRoomRouteToTwoPane(room.id, routeContext),
                onLeaveRoom: () =>
                    _leaveRoom(room, popRoomRouteOnSuccess: true),
                isLeaveRoomPending: _pendingLeaveRoomIds.contains(room.id),
              ),
            ),
          )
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
      _filteredRooms = _filterRooms(_searchQuery);
    });
    _notificationCoordinator?.setActiveRoom(null);
  }

  void _onSearchChanged(String query) {
    setState(() {
      _searchQuery = query;
      _filteredRooms = _filterRooms(query);
    });
  }

  List<RoomSummary> _filterRooms(String query) {
    final normalizedQuery = query.trim().toLowerCase();
    if (normalizedQuery.isEmpty) {
      return _rooms;
    }

    return _rooms
        .where((room) => room.name.toLowerCase().contains(normalizedQuery))
        .toList();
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
      _removeSyncedPinOverrides(_serverRooms);
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });
  }

  List<RoomSummary> _applyRoomOverrides(List<RoomSummary> rooms) {
    return _markRoomAsReadLocally(_applyPinOverrides(rooms), _selectedRoomId);
  }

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

  void _removeSyncedPinOverrides(List<RoomSummary> serverRooms) {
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
              ? room.copyWith(unreadCount: 0, unreadMentionsCount: 0)
              : room,
        )
        .toList(growable: false);
  }

  void _openSettings() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (context) => const SettingsPage()));
  }

  Future<void> _openNewChatActions() async {
    final action = await showModalBottomSheet<_NewChatAction>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 8,
                ),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(
                    'New Chat',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
              ),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                leading: const Icon(Icons.explore_outlined),
                title: const Text('Discover'),
                subtitle: const Text('Find and join public rooms'),
                onTap: () => Navigator.of(context).pop(_NewChatAction.discover),
              ),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                leading: const Icon(Icons.person_add_outlined),
                title: const Text('Direct Chat'),
                subtitle: const Text('Start a private conversation'),
                onTap: () =>
                    Navigator.of(context).pop(_NewChatAction.newDirectChat),
              ),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                leading: const Icon(Icons.group_add_outlined),
                title: const Text('New Room'),
                subtitle: const Text('Create a new group space'),
                onTap: () => Navigator.of(context).pop(_NewChatAction.newRoom),
              ),
            ],
          ),
        ),
      ),
    );

    if (!mounted || action == null) {
      return;
    }

    switch (action) {
      case _NewChatAction.discover:
        Navigator.of(
          context,
        ).push(MaterialPageRoute(builder: (context) => const DiscoverPage()));
      case _NewChatAction.newDirectChat:
        await _openRoomCreationPage(
          builder: (context) => const NewDirectChatPage(),
        );
      case _NewChatAction.newRoom:
        await _openRoomCreationPage(builder: (context) => const NewRoomPage());
    }
  }

  Future<void> _openRoomCreationPage({required WidgetBuilder builder}) async {
    final roomId = await Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: builder));

    if (!mounted || roomId == null) {
      return;
    }

    RequestRoomList().sendSignalToRust();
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

  void _handleAcceptInviteResponse(AcceptRoomInviteResponse response) {
    _handleInviteActionResponse(
      roomId: response.roomId,
      success: response.success,
      error: response.error,
      failurePrefix: 'Failed to accept invite',
    );
  }

  void _handleRejectInviteResponse(RejectRoomInviteResponse response) {
    _handleInviteActionResponse(
      roomId: response.roomId,
      success: response.success,
      error: response.error,
      failurePrefix: 'Failed to reject invite',
    );
  }

  void _handleLeaveRoomResponse(LeaveRoomResponse response) {
    if (!mounted) {
      return;
    }

    final wasSelectedRoom = _selectedRoomId == response.roomId;
    final shouldPopRoomRoute = _leaveRoomRoutePopIds.contains(response.roomId);
    setState(() {
      _pendingLeaveRoomIds.remove(response.roomId);
      _leaveRoomRoutePopIds.remove(response.roomId);
      if (response.success) {
        _pinOverrides.remove(response.roomId);
        _pendingPinRoomIds.remove(response.roomId);
        if (wasSelectedRoom) {
          _selectedRoomId = null;
        }
        _serverRooms = _serverRooms
            .where((room) => room.id != response.roomId)
            .toList(growable: false);
        _rooms = _rooms
            .where((room) => room.id != response.roomId)
            .toList(growable: false);
        _filteredRooms = _filterRooms(_searchQuery);
      }
    });

    if (response.success) {
      if (wasSelectedRoom) {
        _notificationCoordinator?.setActiveRoom(null);
      }
      if (shouldPopRoomRoute &&
          MediaQuery.widthOf(context) < kTwoPaneBreakpoint) {
        Navigator.of(context).maybePop();
      }
      return;
    }

    final message = response.error == null
        ? 'Failed to leave room'
        : 'Failed to leave room: ${response.error}';
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _handleInviteActionResponse({
    required String roomId,
    required bool success,
    required String? error,
    required String failurePrefix,
  }) {
    if (!mounted) {
      return;
    }

    setState(() {
      _pendingInviteRoomIds.remove(roomId);
    });

    if (success) {
      return;
    }

    final message = error == null ? failurePrefix : '$failurePrefix: $error';
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _handleSetRoomPinnedResponse(SetRoomPinnedResponse response) {
    if (!mounted) {
      return;
    }

    setState(() {
      _pendingPinRoomIds.remove(response.roomId);
      if (response.success) {
        _removeSyncedPinOverrides(_serverRooms);
      } else {
        _pinOverrides.remove(response.roomId);
      }
      _rooms = _applyRoomOverrides(_serverRooms);
      _filteredRooms = _filterRooms(_searchQuery);
    });

    if (response.success) {
      return;
    }

    final message = response.error == null
        ? 'Failed to update pinned room'
        : 'Failed to update pinned room: ${response.error}';
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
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
    pinned.sort(compareByLastMessage);
    unpinned.sort(compareByLastMessage);

    return [...invited, ...pinned, ...unpinned];
  }

  void _togglePin(String roomId) {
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
    SetRoomPinnedRequest(roomId: roomId, isPinned: isPinned).sendSignalToRust();
  }
}

// =============================================================================
// Private widgets
// =============================================================================

enum _NewChatAction { discover, newDirectChat, newRoom }

class _SelectableRoomTile extends StatelessWidget {
  final RoomSummary room;
  final bool isSelected;
  final VoidCallback onPinToggle;
  final VoidCallback? onTap;
  final VoidCallback? onAcceptInvite;
  final VoidCallback? onRejectInvite;
  final VoidCallback? onLeaveRoom;
  final bool isInviteActionPending;
  final bool isLeaveRoomPending;
  final bool isPinActionPending;

  const _SelectableRoomTile({
    super.key,
    required this.room,
    required this.isSelected,
    required this.onPinToggle,
    this.onTap,
    this.onAcceptInvite,
    this.onRejectInvite,
    this.onLeaveRoom,
    required this.isInviteActionPending,
    required this.isLeaveRoomPending,
    required this.isPinActionPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final selectedColor = colorScheme.secondaryContainer.withValues(
      alpha: 0.65,
    );
    final borderColor = colorScheme.outlineVariant.withValues(alpha: 0.45);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          color: isSelected && !room.isInvited
              ? selectedColor
              : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected && !room.isInvited
                ? borderColor
                : Colors.transparent,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: RoomTile(
            room: room,
            onPinToggle: onPinToggle,
            onTap: onTap,
            onAcceptInvite: onAcceptInvite,
            onRejectInvite: onRejectInvite,
            onLeaveRoom: onLeaveRoom,
            isInviteActionPending: isInviteActionPending,
            isLeaveRoomPending: isLeaveRoomPending,
            isPinActionPending: isPinActionPending,
          ),
        ),
      ),
    );
  }
}

class _RoomListHeader extends StatelessWidget {
  final VoidCallback onOpenSettings;

  const _RoomListHeader({required this.onOpenSettings});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Material(
      color: colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      child: SafeArea(
        bottom: false,
        child: Container(
          height: kToolbarHeight,
          padding: const EdgeInsetsDirectional.only(start: 16, end: 4),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: colorScheme.outlineVariant.withValues(alpha: 0.35),
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Chats',
                  style: Theme.of(
                    context,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.settings),
                onPressed: onOpenSettings,
              ),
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
              Icon(Icons.forum_outlined, size: 72, color: colorScheme.outline),
              const SizedBox(height: 20),
              Text(
                'Select a room',
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              Text(
                'Choose a conversation from the room list to preview the chat here.',
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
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
            color: Theme.of(context).colorScheme.outline,
          ),
          const SizedBox(height: 16),
          Text(
            'No chats yet',
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Join a room to start chatting',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.outline,
            ),
          ),
        ],
      ),
    );
  }
}

class _NoSearchResultsState extends StatelessWidget {
  final String query;

  const _NoSearchResultsState({required this.query});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final trimmedQuery = query.trim();

    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.search_off, size: 64, color: colorScheme.outline),
          const SizedBox(height: 16),
          Text(
            trimmedQuery.isEmpty
                ? 'No rooms found'
                : 'No rooms match “$trimmedQuery”',
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            'Try a different room name.',
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: colorScheme.outline),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}
