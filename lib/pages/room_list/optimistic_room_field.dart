import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';

/// A field of a room that the list changes ahead of the server.
///
/// While a write of [T] is under way the room shows the new value as an
/// override over what sync says, and takes no second write. A failed write
/// takes the override back; a successful one leaves it until sync agrees,
/// unless [isSyncedOnAnswer].
class OptimisticRoomField<T extends Object> {
  final T Function(RoomSummary room) read;
  final RoomSummary Function(RoomSummary room, T value) apply;

  /// The value a toggle changes [value] to.
  final T Function(T value) toggled;
  final Future<void> Function(String roomId, T value) write;

  /// Told the value that failed to be written.
  final String Function(AppLocalizations l10n, T value) failureMessage;

  /// Whether the hub only answers once the synced field shows the write, so
  /// the server's value takes over even if a later write or another device
  /// changed it in the meantime.
  final bool isSyncedOnAnswer;

  final Set<String> _pendingRoomIds = {};
  final Map<String, T> _overrides = {};

  OptimisticRoomField({
    required this.read,
    required this.apply,
    required this.toggled,
    required this.write,
    required this.failureMessage,
    this.isSyncedOnAnswer = false,
  });

  bool isPending(String roomId) => _pendingRoomIds.contains(roomId);

  /// Whether no room shows a value other than the server's.
  bool get isEmpty => _overrides.isEmpty;

  void begin(String roomId, T value) {
    _pendingRoomIds.add(roomId);
    _overrides[roomId] = value;
  }

  /// Ends the write but keeps showing its value until sync agrees.
  void awaitSync(String roomId) => _pendingRoomIds.remove(roomId);

  void dropOverride(String roomId) => _overrides.remove(roomId);

  void forget(String roomId) {
    _pendingRoomIds.remove(roomId);
    _overrides.remove(roomId);
  }

  List<RoomSummary> applyTo(List<RoomSummary> rooms) {
    if (_overrides.isEmpty) {
      return rooms;
    }

    return rooms
        .map((room) {
          final value = _overrides[room.id];
          return value == null ? room : apply(room, value);
        })
        .toList(growable: false);
  }

  /// Drops the overrides [serverRooms] have caught up with, and those of
  /// rooms that are gone.
  void removeSynced(List<RoomSummary> serverRooms) {
    _overrides.removeWhere((roomId, value) {
      if (_pendingRoomIds.contains(roomId)) {
        return false;
      }

      for (final room in serverRooms) {
        if (room.id == roomId) {
          return read(room) == value;
        }
      }

      return true;
    });
  }
}
