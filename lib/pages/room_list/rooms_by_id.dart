import 'package:flutter/widgets.dart';
import 'package:meteor/models/room_summary.dart';

/// The chats of a session by their ID, telling its listeners whenever one
/// of them may read differently, came or went.
///
/// What shows a room it was not built with takes this rather than a way to
/// look the room up, so that it can only read the room by following it.
abstract interface class RoomsById implements Listenable {
  /// The chat [roomId] as it reads now, or null when there is none.
  RoomSummary? find(String roomId);
}

/// Builds with the chat [roomId] of [rooms], and again only once that chat
/// reads differently, however many others do.
class RoomOf extends StatefulWidget {
  const RoomOf({
    required this.rooms,
    required this.roomId,
    required this.builder,
    super.key,
  });

  final RoomsById rooms;
  final String roomId;
  final Widget Function(BuildContext context, RoomSummary? room) builder;

  @override
  State<RoomOf> createState() => _RoomOfState();
}

class _RoomOfState extends State<RoomOf> {
  RoomSummary? _room;

  @override
  void initState() {
    super.initState();
    widget.rooms.addListener(_onRoomsChanged);
    _room = widget.rooms.find(widget.roomId);
  }

  @override
  void didUpdateWidget(RoomOf oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.rooms, widget.rooms)) {
      oldWidget.rooms.removeListener(_onRoomsChanged);
      widget.rooms.addListener(_onRoomsChanged);
    }
    _room = widget.rooms.find(widget.roomId);
  }

  @override
  void dispose() {
    widget.rooms.removeListener(_onRoomsChanged);
    super.dispose();
  }

  void _onRoomsChanged() {
    final room = widget.rooms.find(widget.roomId);
    if (!identical(room, _room)) {
      setState(() => _room = room);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _room);
}
