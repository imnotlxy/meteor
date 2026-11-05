import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_folders.dart';

RoomSummary _room(
  String id, {
  List<String> folders = const [],
  int unreadCount = 0,
  bool isInvited = false,
}) => RoomSummary(
  id: id,
  name: id,
  folders: folders,
  unreadCount: unreadCount,
  isInvited: isInvited,
);

Map<String, List<String>> _foldersById(List<RoomSummary> rooms) => {
  for (final room in rooms) room.id: room.folders,
};

void main() {
  group('roomFoldersOf', () {
    test('lists each folder once, by name ignoring case', () {
      final folders = roomFoldersOf([
        _room('!a', folders: ['work', 'Family']),
        _room('!b', folders: ['Work']),
        _room('!c', folders: ['work']),
      ]);

      expect(
        [for (final folder in folders) folder.name],
        ['Family', 'Work', 'work'],
      );
    });

    test('counts the unread rooms of each folder', () {
      final folders = roomFoldersOf([
        _room('!a', folders: ['Work'], unreadCount: 2),
        _room('!b', folders: ['Work']),
        _room('!c', folders: ['Work', 'Family'], unreadCount: 1),
      ]);

      expect(folders, const [
        RoomFolder(name: 'Family', unreadCount: 1),
        RoomFolder(name: 'Work', unreadCount: 2),
      ]);
    });

    test('leaves out the folders of invites', () {
      expect(
        roomFoldersOf([
          _room('!a', folders: ['Work'], isInvited: true),
        ]),
        isEmpty,
      );
    });
  });

  test('names longer than a tag can hold are too long', () {
    expect(isRoomFolderNameTooLong('a' * maxRoomFolderNameBytes), isFalse);
    expect(isRoomFolderNameTooLong('a' * (maxRoomFolderNameBytes + 1)), isTrue);
    expect(isRoomFolderNameTooLong('文' * 85), isTrue);
  });

  group('roomFolderChanges', () {
    final rooms = [
      _room('!a', folders: ['Work', 'Family']),
      _room('!b', folders: ['Work']),
      _room('!c'),
    ];

    test('a new folder goes on the chosen rooms only', () {
      expect(
        roomFolderChanges(rooms, name: 'Games', addedRoomIds: {'!b', '!c'}),
        {
          '!b': const RoomFolderChange(added: {'Games'}),
          '!c': const RoomFolderChange(added: {'Games'}),
        },
      );
    });

    test('editing a folder adds and removes rooms', () {
      expect(
        roomFolderChanges(
          rooms,
          previousName: 'Work',
          name: 'Work',
          addedRoomIds: {'!c'},
          removedRoomIds: {'!a'},
        ),
        {
          '!a': const RoomFolderChange(removed: {'Work'}),
          '!c': const RoomFolderChange(added: {'Work'}),
        },
      );
    });

    test('editing a folder leaves the rooms it does not name alone', () {
      expect(
        roomFolderChanges(
          rooms,
          previousName: 'Work',
          name: 'Work',
          addedRoomIds: {'!c'},
        ),
        {
          '!c': const RoomFolderChange(added: {'Work'}),
        },
      );
    });

    test('renaming a folder moves all its rooms but those taken out', () {
      expect(
        roomFolderChanges(
          rooms,
          previousName: 'Work',
          name: 'Job',
          removedRoomIds: {'!b'},
        ),
        {
          '!a': const RoomFolderChange(added: {'Job'}, removed: {'Work'}),
          '!b': const RoomFolderChange(removed: {'Work', 'Job'}),
        },
      );
    });

    test('deleting a folder takes it off every room', () {
      expect(roomFolderChanges(rooms, previousName: 'Work'), {
        '!a': const RoomFolderChange(removed: {'Work'}),
        '!b': const RoomFolderChange(removed: {'Work'}),
      });
    });
  });

  group('RoomFolderEdits', () {
    const addWork = RoomFolderChange(added: {'Work'});
    const addFamily = RoomFolderChange(added: {'Family'});
    const removeWork = RoomFolderChange(removed: {'Work'});
    final server = [
      _room('!a', folders: ['Work']),
      _room('!b'),
    ];

    test('shows the folders set until sync brings them', () {
      final edits = RoomFolderEdits();
      final edit = edits.begin({'!b': addWork});
      edits.finish(edit, failed: false);

      expect(_foldersById(edits.apply(server)), {
        '!a': ['Work'],
        '!b': ['Work'],
      });

      edits.removeSynced(server);
      expect(edits.isEmpty, isFalse);

      edits.removeSynced([
        server[0],
        _room('!b', folders: ['Work']),
      ]);
      expect(edits.isEmpty, isTrue);
    });

    test('keeps the folders set while a write is on its way', () {
      final edits = RoomFolderEdits()..begin({'!b': addWork});

      edits.removeSynced([
        _room('!b', folders: ['Work']),
      ]);

      expect(edits.isEmpty, isFalse);
    });

    test('a failed write puts the room back where the server has it', () {
      final edits = RoomFolderEdits();
      final edit = edits.begin({'!a': removeWork});
      edits.finish(edit, failed: true);

      expect(_foldersById(edits.apply(server))['!a'], ['Work']);
      expect(edits.isEmpty, isTrue);
    });

    test('the later of two writes failing first leaves the earlier one', () {
      final edits = RoomFolderEdits();
      final first = edits.begin({'!b': addWork});
      final second = edits.begin({'!b': addFamily});

      edits.finish(second, failed: true);
      expect(_foldersById(edits.apply(server))['!b'], ['Work']);

      edits.finish(first, failed: false);
      expect(_foldersById(edits.apply(server))['!b'], ['Work']);

      edits.removeSynced([
        server[0],
        _room('!b', folders: ['Work']),
      ]);
      expect(edits.isEmpty, isTrue);
    });

    test('the earlier of two writes failing leaves the later one', () {
      final edits = RoomFolderEdits();
      final first = edits.begin({'!b': addWork});
      final second = edits.begin({'!b': addFamily});

      edits.finish(first, failed: true);
      edits.finish(second, failed: false);

      expect(_foldersById(edits.apply(server))['!b'], ['Family']);

      edits.removeSynced([
        server[0],
        _room('!b', folders: ['Family']),
      ]);
      expect(edits.isEmpty, isTrue);
    });

    test('writes finishing in reverse order both stay until sync', () {
      final edits = RoomFolderEdits();
      final first = edits.begin({'!b': addWork});
      final second = edits.begin({'!b': addFamily});

      edits.finish(second, failed: false);
      edits.removeSynced(server);
      edits.finish(first, failed: false);

      expect(_foldersById(edits.apply(server))['!b'], ['Family', 'Work']);
    });

    test('adding and taking out again settles on what the server has', () {
      final edits = RoomFolderEdits();
      final added = edits.begin({'!b': addWork});
      final removed = edits.begin({'!b': removeWork});
      edits
        ..finish(added, failed: false)
        ..finish(removed, failed: false);

      expect(_foldersById(edits.apply(server))['!b'], isEmpty);

      edits.removeSynced(server);
      expect(edits.isEmpty, isTrue);
    });

    test('forgets rooms the server no longer lists', () {
      final edits = RoomFolderEdits();
      final edit = edits.begin({'!gone': addWork});
      edits
        ..finish(edit, failed: false)
        ..removeSynced(server);

      expect(edits.isEmpty, isTrue);
    });
  });
}
