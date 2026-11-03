import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';

/// Where favourite rooms go relative to each other, following the `order`
/// of their `m.favourite` tags as the spec and other clients do.
///
/// Rooms with an order come first, lowest first; rooms without one follow.
/// Rooms the orders do not tell apart keep [fallback] between them.
int compareFavourites(
  RoomSummary a,
  RoomSummary b,
  int Function(RoomSummary a, RoomSummary b) fallback,
) {
  final aOrder = a.favouriteOrder;
  final bOrder = b.favouriteOrder;
  if (aOrder != null && bOrder != null && aOrder != bOrder) {
    return aOrder.compareTo(bOrder);
  }
  if (aOrder != null && bOrder == null) return -1;
  if (aOrder == null && bOrder != null) return 1;
  return fallback(a, b);
}

/// The tag orders to write so the favourite at [from] in [favourites], which
/// are in their shown order, moves to [to], indexed as if it had been taken
/// out of the list first.
///
/// Only the moved room changes as long as its new neighbours leave room
/// between their orders: it takes the midpoint, with 0 standing in above the
/// first favourite and 1 below the last ordered one. The rooms are
/// renumbered evenly across (0, 1) instead when the neighbours' orders
/// coincide or are too close for a double between them, or when the room
/// lands among favourites that have no order, as rooms without one cannot be
/// placed between each other. Renumbering returns only the rooms whose order
/// changes.
Map<String, double> favouriteOrderWrites(
  List<RoomSummary> favourites,
  int from,
  int to,
) {
  final reordered = List.of(favourites);
  final moved = reordered.removeAt(from);
  reordered.insert(to, moved);

  final previous = to > 0 ? reordered[to - 1] : null;
  final next = to < reordered.length - 1 ? reordered[to + 1] : null;
  final lower = previous == null ? 0.0 : previous.favouriteOrder;
  // Rooms without an order sort after every ordered one, so a room placed
  // above them only has to come after the last ordered room.
  final upper = next?.favouriteOrder ?? 1.0;
  if (lower != null) {
    final midpoint = (lower + upper) / 2;
    if (lower < midpoint && midpoint < upper) {
      return {moved.id: midpoint};
    }
  }
  return _renumbered(reordered);
}

Map<String, double> _renumbered(List<RoomSummary> favourites) {
  final slots = favourites.length + 1;
  return {
    for (final (index, room) in favourites.indexed)
      if (room.favouriteOrder != (index + 1) / slots)
        room.id: (index + 1) / slots,
  };
}

/// Favourite orders the user set, shown before the server has them, and the
/// writes that take them there.
///
/// Writes go out one batch at a time, in the order the moves were made, so
/// the server ends up with the order the user chose last. Orders set while a
/// batch is on its way wait for it and go out together in the next batch,
/// each room with only the last order set for it.
///
/// A room shows its set order until sync brings that order back after its
/// write succeeded. Sync bringing the order the room had before or one this
/// client wrote earlier is an old state or the echo of a superseded write and
/// changes nothing; any other order comes from another client and takes over
/// once nothing is on its way for the room. A failed write drops the orders
/// it carried unless a later move set them again, which puts those rooms
/// back where the server has them.
class FavouriteOrderWrites {
  /// [write] stores a batch of orders on the server; [onWritten] follows each
  /// batch, with the error a failed one threw.
  FavouriteOrderWrites({required this.write, required this.onWritten});

  final Future<void> Function(Map<String, double> orders) write;
  final void Function(HubException? error) onWritten;

  final Map<String, _FavouriteOrderOverride> _overrides = {};
  Map<String, double> _queued = {};
  bool _isWriting = false;

  bool get isEmpty => _overrides.isEmpty;

  /// Shows [orders] in place of what [serverRooms] carry and writes them
  /// after the writes already under way.
  void move(Map<String, double> orders, List<RoomSummary> serverRooms) {
    final serverOrders = {
      for (final room in serverRooms) room.id: room.favouriteOrder,
    };
    for (final MapEntry(key: roomId, value: order) in orders.entries) {
      final override = _overrides.putIfAbsent(
        roomId,
        () => _FavouriteOrderOverride(serverOrders[roomId]),
      );
      override
        ..order = order
        ..isWritten = false;
    }
    _queued.addAll(orders);
    _writeQueued();
  }

  Future<void> _writeQueued() async {
    if (_isWriting) {
      return;
    }
    _isWriting = true;
    while (_queued.isNotEmpty) {
      final batch = _queued;
      _queued = {};
      for (final MapEntry(key: roomId, value: order) in batch.entries) {
        _overrides[roomId]?.oldOrders.add(order);
      }
      HubException? error;
      try {
        await write(batch);
      } on HubException catch (exception) {
        error = exception;
      }
      for (final MapEntry(key: roomId, value: order) in batch.entries) {
        final override = _overrides[roomId];
        if (override == null || _queued.containsKey(roomId)) {
          continue;
        }
        if (error != null) {
          _overrides.remove(roomId);
        } else if (override.order == order) {
          override.isWritten = true;
        }
      }
      onWritten(error);
    }
    _isWriting = false;
  }

  /// Forgets the written orders that [serverRooms] have caught up with or
  /// that another client has changed since.
  void removeSynced(List<RoomSummary> serverRooms) {
    final serverRoomsById = {for (final room in serverRooms) room.id: room};
    _overrides.removeWhere((roomId, override) {
      if (!override.isWritten) {
        return false;
      }
      final room = serverRoomsById[roomId];
      if (room == null || !room.isPinned) {
        return true;
      }
      final serverOrder = room.favouriteOrder;
      return serverOrder == override.order ||
          !override.oldOrders.contains(serverOrder);
    });
  }

  List<RoomSummary> apply(List<RoomSummary> rooms) {
    if (_overrides.isEmpty) {
      return rooms;
    }
    return rooms
        .map((room) {
          final override = _overrides[room.id];
          return override == null || !room.isPinned
              ? room
              : room.copyWith(favouriteOrder: override.order);
        })
        .toList(growable: false);
  }
}

class _FavouriteOrderOverride {
  late double order;

  /// Orders sync may still bring that are older than [order]: the one the
  /// server had when the room was first moved and every one written since.
  final Set<double?> oldOrders;

  /// Whether the server has stored [order].
  bool isWritten = false;

  _FavouriteOrderOverride(double? serverOrder) : oldOrders = {serverOrder};
}
