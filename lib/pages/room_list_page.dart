import 'package:flutter/material.dart';
import 'package:meteor/models/mock_rooms.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room_page.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/widgets/room_tile.dart';

/// The main page that displays a list of all joined Matrix rooms.
///
/// Rooms are sorted by their pinned status and then by the timestamp
/// of their last message.
class RoomListPage extends StatefulWidget {
  const RoomListPage({super.key});

  @override
  State<RoomListPage> createState() => _RoomListPageState();
}

class _RoomListPageState extends State<RoomListPage> {
  List<RoomSummary> _rooms = [];

  @override
  void initState() {
    super.initState();
    _rooms = MockRooms.generateMockRooms();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Chats'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (context) => const SettingsPage()),
              );
            },
          ),
        ],
      ),
      body: _rooms.isEmpty ? const _EmptyState() : _buildRoomList(),
    );
  }

  Widget _buildRoomList() {
    final sortedRooms = _sortRooms(_rooms);
    return ListView.builder(
      itemCount: sortedRooms.length,
      itemBuilder: (context, index) {
        final room = sortedRooms[index];
        return RoomTile(
          room: room,
          onPinToggle: () => _togglePin(room.id),
          onTap: () {
            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (context) => ChatRoomPage(roomName: room.name),
              ),
            );
          },
        );
      },
    );
  }

  List<RoomSummary> _sortRooms(List<RoomSummary> rooms) {
    final pinned = rooms.where((r) => r.isPinned).toList();
    final unpinned = rooms.where((r) => !r.isPinned).toList();

    pinned.sort((a, b) {
      final aTime = a.lastMessage?.timestamp ?? DateTime(1970);
      final bTime = b.lastMessage?.timestamp ?? DateTime(1970);
      return bTime.compareTo(aTime);
    });

    unpinned.sort((a, b) {
      final aTime = a.lastMessage?.timestamp ?? DateTime(1970);
      final bTime = b.lastMessage?.timestamp ?? DateTime(1970);
      return bTime.compareTo(aTime);
    });

    return [...pinned, ...unpinned];
  }

  void _togglePin(String roomId) {
    setState(() {
      final index = _rooms.indexWhere((r) => r.id == roomId);
      if (index != -1) {
        _rooms[index] = _rooms[index].copyWith(
          isPinned: !_rooms[index].isPinned,
        );
      }
    });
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
