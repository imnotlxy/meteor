import 'package:flutter/material.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/models/mock_rooms.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room_page.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/widgets/room_search_bar.dart';
import 'package:meteor/widgets/room_tile.dart';

/// The main room list entry page with responsive single-pane and two-pane modes.
///
/// This page owns all navigation state. Instead of pushing a separate route for
/// the chat detail, it conditionally renders either the room list or the chat
/// page (narrow screens) or both side-by-side (wide screens). This eliminates
/// the need for child pages to self-dismiss on layout changes.
class RoomListPage extends StatefulWidget {
  const RoomListPage({super.key});

  @override
  State<RoomListPage> createState() => _RoomListPageState();
}

class _RoomListPageState extends State<RoomListPage> {
  static const int _leftPaneFlex = 32;
  static const int _rightPaneFlex = 68;

  late final ScrollController _roomListScrollController;
  List<RoomSummary> _rooms = [];
  List<RoomSummary> _filteredRooms = [];
  String _searchQuery = '';
  String? _selectedRoomId;
  bool? _wasTwoPane;

  @override
  void initState() {
    super.initState();
    _rooms = MockRooms.generateMockRooms();
    _filteredRooms = _rooms;
    _roomListScrollController = ScrollController();
  }

  @override
  void dispose() {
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
    final shouldClearSelection =
        _wasTwoPane == true && !isTwoPane && _selectedRoomId != null;
    _wasTwoPane = isTwoPane;

    if (shouldClearSelection) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _clearSelection();
        }
      });
    }

    return isTwoPane ? _buildTwoPaneLayout() : _buildSinglePaneLayout();
  }

  // ---------------------------------------------------------------------------
  // Single-pane layout: show either room list or chat detail, never both.
  // ---------------------------------------------------------------------------

  Widget _buildSinglePaneLayout() {
    final selectedRoom = _selectedRoom;

    if (selectedRoom != null) {
      return _buildSinglePaneDetail(selectedRoom);
    }

    return _buildSinglePaneList();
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
    );
  }

  Widget _buildSinglePaneDetail(RoomSummary room) {
    // PopScope intercepts back gestures / back button and clears the selection
    // instead of popping the (only) route.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _clearSelection();
        }
      },
      child: KeyedSubtree(
        key: ValueKey(room.id),
        child: ChatRoomPage(roomName: room.name, onBack: _clearSelection),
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
            child: Column(
              children: [
                _RoomListHeader(onOpenSettings: _openSettings),
                RoomSearchBar(onChanged: _onSearchChanged),
                Expanded(child: _buildRoomListBody(isTwoPane: true)),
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

    return KeyedSubtree(
      key: ValueKey(selectedRoom.id),
      child: ChatRoomPage(roomName: selectedRoom.name),
    );
  }

  // ---------------------------------------------------------------------------
  // Shared helpers
  // ---------------------------------------------------------------------------

  Widget _buildRoomListBody({required bool isTwoPane}) {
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
      itemCount: sortedRooms.length,
      itemBuilder: (context, index) {
        final room = sortedRooms[index];
        final isSelected = isTwoPane && room.id == _selectedRoomId;

        return _SelectableRoomTile(
          key: ValueKey(room.id),
          room: room,
          isSelected: isSelected,
          onPinToggle: () => _togglePin(room.id),
          onTap: () => _selectRoom(room),
        );
      },
    );
  }

  void _selectRoom(RoomSummary room) {
    setState(() {
      _selectedRoomId = room.id;
    });
  }

  void _clearSelection() {
    setState(() {
      _selectedRoomId = null;
    });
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

  void _openSettings() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (context) => const SettingsPage()));
  }

  List<RoomSummary> _sortRooms(List<RoomSummary> rooms) {
    final pinned = rooms.where((room) => room.isPinned).toList();
    final unpinned = rooms.where((room) => !room.isPinned).toList();

    int compareByLastMessage(RoomSummary a, RoomSummary b) {
      final aTime = a.lastMessage?.timestamp ?? DateTime(1970);
      final bTime = b.lastMessage?.timestamp ?? DateTime(1970);
      return bTime.compareTo(aTime);
    }

    pinned.sort(compareByLastMessage);
    unpinned.sort(compareByLastMessage);

    return [...pinned, ...unpinned];
  }

  void _togglePin(String roomId) {
    setState(() {
      final index = _rooms.indexWhere((room) => room.id == roomId);
      if (index == -1) {
        return;
      }

      _rooms[index] = _rooms[index].copyWith(isPinned: !_rooms[index].isPinned);
      _filteredRooms = _filterRooms(_searchQuery);
    });
  }
}

// =============================================================================
// Private widgets
// =============================================================================

class _SelectableRoomTile extends StatelessWidget {
  final RoomSummary room;
  final bool isSelected;
  final VoidCallback onPinToggle;
  final VoidCallback onTap;

  const _SelectableRoomTile({
    super.key,
    required this.room,
    required this.isSelected,
    required this.onPinToggle,
    required this.onTap,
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
          color: isSelected ? selectedColor : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected ? borderColor : Colors.transparent,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: RoomTile(room: room, onPinToggle: onPinToggle, onTap: onTap),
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
