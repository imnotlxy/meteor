import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// What the page that adds rooms to a space tells the user of.
enum AddSpaceRoomsReport {
  /// Every chosen room is in the space; the page has nothing left to do.
  added,

  /// Some or all of them could not be added.
  addFailed,
}

/// The joined rooms and spaces that can be added to a space, the ones the
/// user chose among them, and the adding of those. Direct chats are left
/// out: they belong to two people, not to a community.
class AddSpaceRoomsModel extends PageModel<AddSpaceRoomsReport> {
  AddSpaceRoomsModel(
    this._hub, {
    required this.spaceId,
    required Set<String> existingChildIds,
  }) {
    _candidates =
        (_hub.roomList() ?? const [])
            .where(
              (room) =>
                  !room.isInvited &&
                  !room.isDirect &&
                  room.id != spaceId &&
                  !existingChildIds.contains(room.id),
            )
            .toList()
          ..sort(_compareCandidates);
  }

  final AccountCommands _hub;
  final String spaceId;
  late List<RoomSummary> _candidates;
  final Set<String> _selectedIds = {};
  String _query = '';

  late final PendingChanges<String> _adding = pendingChanges();

  /// Also once they are added, while the page closes.
  bool get isAdding => _adding.isNotEmpty || _isDone;
  bool _isDone = false;

  int get selectedCount => _selectedIds.length;

  bool isSelected(String roomId) => _selectedIds.contains(roomId);

  /// The candidates whose name has the query in it, all without one.
  List<RoomSummary> get visibleCandidates {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) {
      return _candidates;
    }
    return _candidates
        .where((room) => room.name.toLowerCase().contains(query))
        .toList(growable: false);
  }

  set query(String query) => update(() => _query = query);

  void toggle(String roomId) => update(() {
    if (!_selectedIds.remove(roomId)) {
      _selectedIds.add(roomId);
    }
  });

  Future<void> addSelected() async {
    final outcome = await _adding.run(
      spaceId,
      () => _hub.addRoomsToSpace(spaceId, _selectedIds.toList()),
    );
    if (outcome.wasDropped) {
      return;
    }
    final result = outcome.value;
    final error = outcome.error ?? result?.error;
    if (error == null) {
      update(() => _isDone = true);
      report(AddSpaceRoomsReport.added);
      return;
    }
    if (result != null) {
      // Only the rooms that failed stay selected, so retrying does not add
      // the others again.
      final added = result.addedRoomIds.toSet();
      update(() {
        _selectedIds.removeAll(added);
        _candidates = _candidates
            .where((room) => !added.contains(room.id))
            .toList(growable: false);
      });
    }
    report(AddSpaceRoomsReport.addFailed, error);
  }

  /// Rooms come first, since nesting spaces is the rarer case.
  static int _compareCandidates(RoomSummary a, RoomSummary b) {
    if (a.isSpace != b.isSpace) {
      return a.isSpace ? 1 : -1;
    }
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }
}
