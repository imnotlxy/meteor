import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';

/// Lets the user choose a joined room and confirm forwarding a message to it.
class ForwardMessagePage extends StatefulWidget {
  const ForwardMessagePage({
    super.key,
    required this.sourceRoomId,
    this.sourceThreadRootEventId,
    required this.message,
  });

  final String sourceRoomId;

  /// Set when forwarding from a thread view.
  final String? sourceThreadRootEventId;
  final ChatMessage message;

  @override
  State<ForwardMessagePage> createState() => _ForwardMessagePageState();
}

class _ForwardMessagePageState extends State<ForwardMessagePage> {
  late final StreamSubscription _roomListSubscription;
  List<RoomSummary> _rooms = const [];
  String? _pendingRoomId;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _roomListSubscription = HubEvents.roomList.listen(_applyRooms);
    unawaited(_loadRooms());
  }

  @override
  void dispose() {
    _roomListSubscription.cancel();
    super.dispose();
  }

  Future<void> _loadRooms() async {
    try {
      _applyRooms(await Hub.roomList());
    } on HubException {
      // Wait for the next pushed room list instead.
    }
  }

  void _applyRooms(List<RoomSummary> allRooms) {
    if (!mounted) return;

    final rooms =
        allRooms.where((room) => !room.isInvited && !room.isSpace).toList()
          ..sort(_compareRooms);
    setState(() {
      _rooms = rooms;
      _isLoading = false;
    });
  }

  static int _compareRooms(RoomSummary left, RoomSummary right) {
    if (left.isPinned != right.isPinned) {
      return left.isPinned ? -1 : 1;
    }
    final leftTime = left.lastMessage?.timestamp;
    final rightTime = right.lastMessage?.timestamp;
    if (leftTime != null && rightTime != null) {
      return rightTime.compareTo(leftTime);
    }
    if (leftTime != null) return -1;
    if (rightTime != null) return 1;
    return left.name.toLowerCase().compareTo(right.name.toLowerCase());
  }

  Future<void> _selectRoom(RoomSummary room) async {
    if (_pendingRoomId != null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Forward message?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Forward this message to ${room.name}?'),
            const SizedBox(height: 12),
            Text(
              widget.message.previewText,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(dialogContext).textTheme.bodyMedium?.copyWith(
                color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Forward'),
          ),
        ],
      ),
    );

    if (!mounted || confirmed != true) return;
    final eventId = widget.message.eventId;
    if (eventId == null) return;

    setState(() => _pendingRoomId = room.id);
    try {
      await Hub.forwardMessage(
        sourceRoomId: widget.sourceRoomId,
        sourceThreadRootEventId: widget.sourceThreadRootEventId,
        sourceEventId: eventId,
        targetRoomId: room.id,
      );
      if (!mounted) return;
      Navigator.of(context).pop(room.name);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() => _pendingRoomId = null);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Forward to')),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _rooms.isEmpty
          ? const Center(child: Text('No rooms available'))
          : ListView.separated(
              itemCount: _rooms.length,
              separatorBuilder: (context, index) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final room = _rooms[index];
                final isPending = room.id == _pendingRoomId;
                return ListTile(
                  enabled: _pendingRoomId == null,
                  leading: Avatar(
                    name: room.name,
                    avatarUrl: room.avatarUrl,
                    roomId: room.id,
                    presenceState: room.presenceState,
                    radius: 20,
                  ),
                  title: Text(
                    room.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: room.lastMessage == null
                      ? null
                      : Text(
                          room.lastMessage!.content,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                  trailing: isPending
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.chevron_right),
                  onTap: () => _selectRoom(room),
                );
              },
            ),
    );
  }
}
