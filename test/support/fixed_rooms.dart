import 'package:flutter/foundation.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/rooms_by_id.dart';

/// Rooms by their ID for a widget that follows them, which change only
/// when a test [put]s one.
class FixedRooms extends ChangeNotifier implements RoomsById {
  FixedRooms([Map<String, RoomSummary> rooms = const {}]) : _rooms = {...rooms};

  final Map<String, RoomSummary> _rooms;

  @override
  RoomSummary? find(String roomId) => _rooms[roomId];

  void put(RoomSummary room) {
    _rooms[room.id] = room;
    notifyListeners();
  }
}
