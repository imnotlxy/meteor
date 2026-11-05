import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/room_summary.dart';

/// A custom folder of the room list, made up of the rooms carrying its `u.*`
/// tag; it exists only as long as one of them does.
@immutable
class RoomFolder {
  final String name;

  /// How many of its rooms wait for the user, shown on its chip like the
  /// unread filter's count.
  final int unreadCount;

  const RoomFolder({required this.name, this.unreadCount = 0});

  @override
  bool operator ==(Object other) =>
      other is RoomFolder &&
      other.name == name &&
      other.unreadCount == unreadCount;

  @override
  int get hashCode => Object.hash(name, unreadCount);
}

/// The longest folder name a tag can hold: the spec limits tag names to 255
/// bytes, two of which go to the `u.` prefix.
const maxRoomFolderNameBytes = 253;

bool isRoomFolderNameTooLong(String name) =>
    utf8.encode(name).length > maxRoomFolderNameBytes;

/// Folders sort by name, ignoring case, so that they stay where the user
/// last saw them whatever happens in their rooms.
int compareRoomFolderNames(String a, String b) {
  final byLowerCase = a.toLowerCase().compareTo(b.toLowerCase());
  return byLowerCase != 0 ? byLowerCase : a.compareTo(b);
}

bool isSameRoomFolders(List<String> a, List<String> b) =>
    setEquals(a.toSet(), b.toSet());

/// The folders [rooms] are in, sorted by name.
List<RoomFolder> roomFoldersOf(Iterable<RoomSummary> rooms) {
  final unreadCounts = <String, int>{};
  for (final room in rooms) {
    if (room.isInvited) {
      continue;
    }
    for (final folder in room.folders) {
      unreadCounts[folder] =
          (unreadCounts[folder] ?? 0) + (room.isUnread ? 1 : 0);
    }
  }
  final names = unreadCounts.keys.toList()..sort(compareRoomFolderNames);
  return [
    for (final name in names)
      RoomFolder(name: name, unreadCount: unreadCounts[name]!),
  ];
}

/// What an edit does to the folders of one room. Edits say only what changes,
/// so that one failing never takes away what another added.
@immutable
class RoomFolderChange {
  final Set<String> added;
  final Set<String> removed;

  const RoomFolderChange({this.added = const {}, this.removed = const {}});

  List<String> applyTo(List<String> folders) =>
      ({...folders}
            ..removeAll(removed)
            ..addAll(added))
          .toList()
        ..sort(compareRoomFolderNames);

  @override
  bool operator ==(Object other) =>
      other is RoomFolderChange &&
      setEquals(other.added, added) &&
      setEquals(other.removed, removed);

  @override
  int get hashCode => Object.hash(
    Object.hashAllUnordered(added),
    Object.hashAllUnordered(removed),
  );
}

/// What a folder edit changes in each of [rooms] whose folders it changes:
/// [addedRoomIds] go in folder [name] and [removedRoomIds] go out, and a new
/// [name] for [previousName] moves every other room in that folder along.
/// Without [name], folder [previousName] is deleted.
Map<String, RoomFolderChange> roomFolderChanges(
  Iterable<RoomSummary> rooms, {
  String? previousName,
  String? name,
  Set<String> addedRoomIds = const {},
  Set<String> removedRoomIds = const {},
}) {
  final isRenamed = previousName != null && name != previousName;
  final changes = <String, RoomFolderChange>{};
  for (final room in rooms) {
    final isInPrevious = room.folders.contains(previousName);
    final isRemoved = removedRoomIds.contains(room.id);
    final belongs =
        name != null &&
        !isRemoved &&
        (addedRoomIds.contains(room.id) || (isRenamed && isInPrevious));
    final change = RoomFolderChange(
      added: {if (name != null && belongs) name},
      removed: {
        if (previousName != null && isRenamed && isInPrevious) previousName,
        if (name != null && isRemoved) name,
      },
    );
    if (!isSameRoomFolders(change.applyTo(room.folders), room.folders)) {
      changes[room.id] = change;
    }
  }
  return changes;
}

class _PendingFolderEdit {
  final int id;
  final RoomFolderChange change;
  bool isInFlight = true;

  _PendingFolderEdit(this.id, this.change);
}

/// Folder edits the user made, shown on top of what sync reports until sync
/// reports them too.
///
/// Each room keeps its edits in the order they were made, so any of them can
/// end on its own: a failed edit drops out whatever became of the others, and
/// the room shows the edits left on top of what the server has.
class RoomFolderEdits {
  final Map<String, List<_PendingFolderEdit>> _edits = {};
  int _nextId = 0;

  bool get isEmpty => _edits.isEmpty;

  /// Shows [changes] until [finish] is called with the id returned here.
  int begin(Map<String, RoomFolderChange> changes) {
    final id = _nextId++;
    for (final MapEntry(key: roomId, value: change) in changes.entries) {
      (_edits[roomId] ??= []).add(_PendingFolderEdit(id, change));
    }
    return id;
  }

  /// Ends the write of edit [id]. A failed edit is undone at once; a stored
  /// one stays shown until sync brings it.
  void finish(int id, {required bool failed}) {
    _edits.removeWhere((_, edits) {
      for (final edit in edits) {
        if (edit.id == id) {
          edit.isInFlight = false;
        }
      }
      if (failed) {
        edits.removeWhere((edit) => edit.id == id);
      }
      return edits.isEmpty;
    });
  }

  void forget(String roomId) => _edits.remove(roomId);

  /// Forgets the edits of rooms [serverRooms] have caught up with or no
  /// longer list.
  void removeSynced(List<RoomSummary> serverRooms) {
    if (_edits.isEmpty) {
      return;
    }
    final serverRoomsById = {for (final room in serverRooms) room.id: room};
    _edits.removeWhere((roomId, edits) {
      if (edits.any((edit) => edit.isInFlight)) {
        return false;
      }
      final room = serverRoomsById[roomId];
      return room == null ||
          isSameRoomFolders(_applied(edits, room.folders), room.folders);
    });
  }

  List<RoomSummary> apply(List<RoomSummary> rooms) {
    if (_edits.isEmpty) {
      return rooms;
    }
    return rooms
        .map((room) {
          final edits = _edits[room.id];
          return edits == null
              ? room
              : room.copyWith(folders: _applied(edits, room.folders));
        })
        .toList(growable: false);
  }

  static List<String> _applied(
    List<_PendingFolderEdit> edits,
    List<String> folders,
  ) => edits.fold(folders, (folders, edit) => edit.change.applyTo(folders));
}
