import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/favourite_order.dart';
import 'package:meteor/pages/room_list/room_folder_editor_page.dart';
import 'package:meteor/pages/room_list/room_folders.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/builders.dart';
import '../../support/fake_native.dart';

Map<String, Object?> _room(
  String name, {
  int? at,
  bool isInvited = false,
  bool isPinned = false,
  bool isLowPriority = false,
  double? favouriteOrder,
  List<String> folders = const [],
  bool isDirect = false,
  bool isSpace = false,
  int unreadCount = 0,
  int unreadMentionsCount = 0,
  bool isMarkedUnread = false,
  bool isOutdatedVersion = false,
  String notificationMode = 'allMessages',
  List<String> aliases = const [],
}) => roomJson(
  id: '!$name:localhost',
  name: name,
  lastMessage: at == null ? null : lastMessageJson(timestampMillis: at),
  isInvited: isInvited,
  isPinned: isPinned,
  isLowPriority: isLowPriority,
  favouriteOrder: favouriteOrder,
  folders: folders,
  isDirect: isDirect,
  isSpace: isSpace,
  unreadCount: unreadCount,
  unreadMentionsCount: unreadMentionsCount,
  isMarkedUnread: isMarkedUnread,
  isOutdatedVersion: isOutdatedVersion,
  notificationMode: notificationMode,
  aliases: aliases,
);

String _id(String name) => '!$name:localhost';

List<String> _names(Iterable<RoomSummary> rooms) => [
  for (final room in rooms) room.name,
];

/// The room list as the page put it together before it had a model: every
/// change of a room copied the list, filtered every room and sorted the four
/// groups anew. Kept to tell that the model's short way ends up the same.
class _WholeListEveryTime {
  List<RoomSummary> serverRooms = const [];
  List<RoomSummary> rooms = const [];
  String query = '';
  Set<RoomListFilter> filters = const {};
  String? folder;
  String? openRoomId;

  void takeServerRooms(List<RoomSummary> rooms) {
    serverRooms = rooms;
    reapply();
  }

  void reapply() {
    rooms = _readLocally(
      serverRooms.where((room) => !room.isSpace).toList(),
      openRoomId,
    );
  }

  void open(String roomId) {
    openRoomId = roomId;
    rooms = _readLocally(rooms, roomId);
  }

  static List<RoomSummary> _readLocally(
    List<RoomSummary> rooms,
    String? roomId,
  ) => [
    for (final room in rooms)
      room.id == roomId
          ? room.copyWith(
              unreadCount: 0,
              unreadMentionsCount: 0,
              isMarkedUnread: false,
            )
          : room,
  ];

  static bool _isListed(RoomSummary room) => !room.isOutdatedVersion;

  bool _matchesSearch(RoomSummary room) {
    final normalizedQuery = query.trim().toLowerCase();
    return normalizedQuery.isEmpty ||
        room.name.toLowerCase().contains(normalizedQuery);
  }

  List<RoomFolder> get folders => roomFoldersOf(rooms.where(_isListed));

  String? get shownFolder =>
      folders.any((candidate) => candidate.name == folder) ? folder : null;

  List<RoomSummary> get listed => _sort(rooms.where(_isListed).toList());

  List<RoomSummary> get shown {
    final folder = shownFolder;
    return _sort(
      rooms
          .where(
            (room) =>
                _isListed(room) &&
                _matchesSearch(room) &&
                RoomListFilter.matchAll(filters, room) &&
                (folder == null || room.folders.contains(folder)),
          )
          .toList(),
    );
  }

  Map<RoomListFilter, int> get filterCounts => RoomListFilter.countsOf(
    rooms.where((room) => _isListed(room) && _matchesSearch(room)),
  );

  int get waitingChatsCount => rooms
      .where((room) => _isListed(room) && (room.isInvited || room.isUnread))
      .length;

  /// The page's sort, made stable: it relied on `List.sort`, which keeps
  /// rooms it does not tell apart in place only in short lists.
  static List<RoomSummary> _sort(List<RoomSummary> rooms) {
    final invited = rooms.where((room) => room.isInvited).toList();
    List<RoomSummary> joinedWith(RoomPriority priority) => rooms
        .where((room) => !room.isInvited && room.priority == priority)
        .toList();
    final pinned = joinedWith(RoomPriority.favourite);
    final normal = joinedWith(RoomPriority.normal);
    final lowPriority = joinedWith(RoomPriority.lowPriority);

    int compareByLastMessage(RoomSummary a, RoomSummary b) {
      final aTime = a.latestMessage?.timestamp ?? DateTime(1970);
      final bTime = b.latestMessage?.timestamp ?? DateTime(1970);
      return bTime.compareTo(aTime);
    }

    _stableSort(invited, compareByLastMessage);
    _stableSort(
      pinned,
      (a, b) => compareFavourites(a, b, compareByLastMessage),
    );
    _stableSort(normal, compareByLastMessage);
    _stableSort(lowPriority, compareByLastMessage);

    return [...invited, ...pinned, ...normal, ...lowPriority];
  }

  static void _stableSort(
    List<RoomSummary> rooms,
    int Function(RoomSummary a, RoomSummary b) compare,
  ) {
    for (var end = 1; end < rooms.length; end++) {
      final room = rooms[end];
      var index = end;
      while (index > 0 && compare(rooms[index - 1], room) > 0) {
        rooms[index] = rooms[index - 1];
        index--;
      }
      rooms[index] = room;
    }
  }
}

void main() {
  late FakeNative native;
  late RoomListModel model;

  /// Starts a model on [rooms], past the first event of the list, which
  /// always tells of every room.
  Future<void> useRooms(List<Map<String, Object?>> rooms) async {
    native = FakeNative(rooms: rooms);
    MeteorNative.instanceForTesting = native;
    model = RoomListModel(commands: Hub, events: HubEvents);
    addTearDown(model.dispose);
    expect(model.start(), isTrue);
    native.emitRooms(rooms);
    await pumpEventQueue();
  }

  tearDown(() => MeteorNative.instanceForTesting = null);

  group('order', () {
    test('invites, favourites, chats and low priority follow each other, '
        'each by its latest message', () async {
      await useRooms([
        _room('low new', at: 90, isLowPriority: true),
        _room('chat old', at: 10),
        _room('favourite old', at: 5, isPinned: true),
        _room('invite', isInvited: true),
        _room('chat new', at: 80),
        _room('favourite new', at: 70, isPinned: true),
        _room('low old', at: 1, isLowPriority: true),
        _room('chat silent'),
      ]);

      expect(_names(model.shown), [
        'invite',
        'favourite new',
        'favourite old',
        'chat new',
        'chat old',
        'chat silent',
        'low new',
        'low old',
      ]);
      expect(model.listed, model.shown);
    });

    test(
      'favourites the user put in order come by it, before the others',
      () async {
        await useRooms([
          _room('unordered new', at: 90, isPinned: true),
          _room('second', at: 1, isPinned: true, favouriteOrder: 0.6),
          _room('first', at: 2, isPinned: true, favouriteOrder: 0.3),
          _room('unordered old', at: 50, isPinned: true),
        ]);

        expect(_names(model.shown), [
          'first',
          'second',
          'unordered new',
          'unordered old',
        ]);
      },
    );

    test('a pinned invite stays among the invites', () async {
      await useRooms([
        _room('favourite', at: 5, isPinned: true),
        _room('invite', isInvited: true, isPinned: true),
      ]);

      expect(_names(model.shown), ['invite', 'favourite']);
    });

    test('rooms the order does not tell apart keep the order sync tells '
        'them in, however many there are', () async {
      final rooms = [
        for (var index = 0; index < 100; index++) _room('r$index'),
      ];
      await useRooms(rooms);

      expect(_names(model.shown), [
        for (var index = 0; index < 100; index++) 'r$index',
      ]);
    });

    test('spaces are no chats, and a room replaced by its successor is known '
        'but not listed', () async {
      await useRooms([
        _room('space', isSpace: true),
        _room('space invite', isSpace: true, isInvited: true),
        _room('old', isOutdatedVersion: true, unreadCount: 3),
        _room('chat'),
      ]);

      expect(_names(model.shown), ['chat']);
      expect(_names(model.rooms), ['old', 'chat']);
      expect(model.find(_id('old')), isNotNull);
      expect(model.find(_id('space')), isNull);
      expect(model.findServerRoom(_id('space')), isNotNull);
      expect(_names(model.spaceInvites), ['space invite']);
      expect(model.waitingChatsCount, 0);
      expect(model.hasListedRooms, isTrue);
    });
  });

  group('search, filters and folders', () {
    setUp(
      () => useRooms([
        _room('Alpha', at: 5, unreadCount: 2, folders: ['Work']),
        _room('alphabet', at: 4, isDirect: true),
        _room('Beta', at: 3, unreadMentionsCount: 1, folders: ['Work', 'Fun']),
        _room('Gamma', at: 2, isInvited: true),
        _room('Delta', at: 1, isMarkedUnread: true, isLowPriority: true),
      ]),
    );

    test('the search narrows to the rooms whose name has it, whatever the '
        'case and the space around it', () {
      model.query = '  ALPHA ';

      expect(_names(model.shown), ['Alpha', 'alphabet']);
      expect(model.query, '  ALPHA ');
      expect(model.isUnfiltered, isFalse);
      expect(_names(model.listed), [
        'Gamma',
        'Alpha',
        'alphabet',
        'Beta',
        'Delta',
      ]);
    });

    test('the search does not look at aliases', () {
      native.emitRoom(_room('Alpha', at: 5, aliases: ['#beta:localhost']));

      model.query = 'beta';

      expect(_names(model.shown), ['Beta']);
    });

    test('filters combine, and one lets go of those it excludes', () {
      model.toggleFilter(RoomListFilter.unread);
      expect(_names(model.shown), ['Alpha', 'Beta', 'Delta']);

      model.toggleFilter(RoomListFilter.mentions);
      expect(_names(model.shown), ['Beta']);

      model.toggleFilter(RoomListFilter.invites);
      expect(model.filters, {RoomListFilter.invites});
      expect(_names(model.shown), ['Gamma']);

      model.toggleFilter(RoomListFilter.invites);
      expect(model.filters, isEmpty);
      expect(model.isUnfiltered, isTrue);
    });

    test('a folder narrows along with the filters that take one', () {
      model.toggleFilter(RoomListFilter.unread);
      model.selectFolder('Work');

      expect(model.shownFolder, 'Work');
      expect(model.filters, {RoomListFilter.unread});
      expect(_names(model.shown), ['Alpha', 'Beta']);

      model.toggleFilter(RoomListFilter.invites);
      expect(model.shownFolder, isNull);

      model.selectFolder('Fun');
      expect(model.filters, isEmpty);
      expect(_names(model.shown), ['Beta']);
    });

    test('the folders are those of the listed rooms by name, with the rooms '
        'that wait in each', () {
      expect(model.folders, const [
        RoomFolder(name: 'Fun', unreadCount: 1),
        RoomFolder(name: 'Work', unreadCount: 2),
      ]);
      expect(model.folderNames, ['Fun', 'Work']);
      expect(_names(model.folderCandidates), [
        'Alpha',
        'alphabet',
        'Beta',
        'Delta',
      ]);
    });

    test('every room shows again once the chosen folder lost its last room, '
        'and the folder narrows again when a room is back in it', () async {
      model.selectFolder('Fun');
      expect(_names(model.shown), ['Beta']);
      final passes = model.wholeListPasses;

      native.emitRoom(_room('Beta', at: 3, folders: ['Work']));
      await pumpEventQueue();

      expect(model.shownFolder, isNull);
      expect(_names(model.shown), [
        'Gamma',
        'Alpha',
        'alphabet',
        'Beta',
        'Delta',
      ]);

      native.emitRoom(_room('Delta', at: 1, folders: ['Fun']));
      await pumpEventQueue();

      expect(model.shownFolder, 'Fun');
      expect(_names(model.shown), ['Delta']);
      expect(model.wholeListPasses, passes);
    });

    test('the counted filters count the rooms the search leaves, and the '
        'waiting chats every listed one', () {
      expect(model.filterCounts, {
        RoomListFilter.unread: 3,
        RoomListFilter.mentions: 1,
        RoomListFilter.invites: 1,
      });
      expect(model.waitingChatsCount, 4);

      model.query = 'alpha';

      expect(model.filterCounts, {
        RoomListFilter.unread: 1,
        RoomListFilter.mentions: 0,
        RoomListFilter.invites: 0,
      });
      expect(model.waitingChatsCount, 4);
    });

    test('favourites can be reordered only while every room shows and '
        'there are two of them', () async {
      expect(model.reorderableFavouritesRange(model.shown), isNull);

      native.emitRooms([
        _room('Gamma', at: 2, isInvited: true),
        _room('One', at: 9, isPinned: true),
        _room('Two', at: 8, isPinned: true),
        _room('Chat', at: 7),
      ], wholeList: true);
      await pumpEventQueue();

      expect(model.reorderableFavouritesRange(model.shown), (start: 1, end: 3));
      expect(_names(model.shownFavourites), ['One', 'Two']);

      model.query = 'o';
      expect(model.reorderableFavouritesRange(model.shown), isNull);
      model.query = '';
      model.toggleFilter(RoomListFilter.pinned);
      expect(model.reorderableFavouritesRange(model.shown), isNull);
    });
  });

  group('a room that reads differently', () {
    test('takes its new place without the others being sorted, filtered or '
        'counted again', () async {
      await useRooms([
        for (var index = 0; index < 50; index++) _room('r$index', at: index),
      ]);
      final passes = model.wholeListPasses;
      final shownBefore = model.shown;
      var notified = 0;
      model.addListener(() => notified++);
      final changed = <String>[];
      model.onRoomChanged = (room) => changed.add(room.name);

      native.emitRoom(_room('r3', at: 100, unreadCount: 2, folders: ['Work']));
      await pumpEventQueue();

      expect(model.wholeListPasses, passes);
      expect(notified, 1);
      expect(changed, ['r3']);
      expect(model.shown.first.name, 'r3');
      expect(model.shownIndexOf(_id('r3')), 0);
      expect(model.shownIndexOf(_id('r49')), 1);
      expect(model.shownIndexOf(_id('r0')), 49);
      expect(model.shownIndexOf(_id('nowhere')), isNull);
      expect(model.waitingChatsCount, 1);
      expect(model.filterCounts[RoomListFilter.unread], 1);
      expect(model.folders, const [RoomFolder(name: 'Work', unreadCount: 1)]);
      expect(
        identical(model.find(_id('r7')), shownBefore[49 - 7]),
        isTrue,
        reason: 'the other rooms are the ones they were',
      );
      expect(shownBefore.first.name, 'r49', reason: 'a list handed out stays');
      expect(identical(model.shown, model.shown), isTrue);
    });

    test('with only a new latest message leaves the folders as they were, '
        'and their names unsorted', () async {
      await useRooms([
        for (var index = 0; index < 30; index++)
          _room(
            'r$index',
            at: index,
            folders: [
              if (index % 3 == 0) 'Work',
              if (index % 5 == 0) 'fun',
              if (index == 7) 'Alone',
            ],
            unreadCount: index == 6 ? 1 : 0,
          ),
      ]);
      const folders = [
        RoomFolder(name: 'Alone', unreadCount: 0),
        RoomFolder(name: 'fun', unreadCount: 0),
        RoomFolder(name: 'Work', unreadCount: 1),
      ];
      expect(model.folders, folders);
      final handedOut = model.folders;
      final sorts = model.folderNameSorts;
      final passes = model.wholeListPasses;

      native.emitRoom(_room('r3', at: 100, folders: ['Work']));
      native.emitRoom(_room('r7', at: 101, folders: ['Alone']));
      native.emitRoom(_room('r6', at: 102, folders: ['Work'], unreadCount: 4));
      await pumpEventQueue();

      expect(_names(model.shown.take(3)), ['r6', 'r7', 'r3']);
      expect(model.folderNameSorts, sorts);
      expect(model.wholeListPasses, passes);
      expect(identical(model.folders, handedOut), isTrue);
      expect(model.folders, folders);
    });

    test('brings and takes folders at their place among the names, and '
        'changes what they count, without the names being sorted', () async {
      await useRooms([
        _room('a', at: 3, folders: ['Work']),
        _room('b', at: 2, folders: ['fun']),
        _room('c', at: 1),
      ]);
      final sorts = model.folderNameSorts;
      var handedOut = model.folders;
      Future<void> change(
        Map<String, Object?> room,
        List<RoomFolder> folders, {
        bool isShownDifferently = true,
      }) async {
        native.emitRoom(room);
        await pumpEventQueue();
        expect(model.folders, folders);
        expect(model.folderNames, [for (final folder in folders) folder.name]);
        expect(identical(model.folders, handedOut), !isShownDifferently);
        handedOut = model.folders;
      }

      await change(
        _room('c', at: 1, folders: ['Garden', 'work', 'Alpha']),
        const [
          RoomFolder(name: 'Alpha', unreadCount: 0),
          RoomFolder(name: 'fun', unreadCount: 0),
          RoomFolder(name: 'Garden', unreadCount: 0),
          RoomFolder(name: 'Work', unreadCount: 0),
          RoomFolder(name: 'work', unreadCount: 0),
        ],
      );
      await change(
        _room('c', at: 1, folders: ['Garden', 'Alpha'], unreadCount: 1),
        const [
          RoomFolder(name: 'Alpha', unreadCount: 1),
          RoomFolder(name: 'fun', unreadCount: 0),
          RoomFolder(name: 'Garden', unreadCount: 1),
          RoomFolder(name: 'Work', unreadCount: 0),
        ],
      );
      // Another room of a folder there is, as read as the folder's others.
      await change(_room('a', at: 3, folders: ['Work', 'fun']), const [
        RoomFolder(name: 'Alpha', unreadCount: 1),
        RoomFolder(name: 'fun', unreadCount: 0),
        RoomFolder(name: 'Garden', unreadCount: 1),
        RoomFolder(name: 'Work', unreadCount: 0),
      ], isShownDifferently: false);
      await change(_room('c', at: 1, folders: ['Garden', 'Alpha']), const [
        RoomFolder(name: 'Alpha', unreadCount: 0),
        RoomFolder(name: 'fun', unreadCount: 0),
        RoomFolder(name: 'Garden', unreadCount: 0),
        RoomFolder(name: 'Work', unreadCount: 0),
      ]);
      // An invite is in no folder yet, whatever tags it brings.
      await change(
        _room('c', at: 1, folders: ['Garden', 'Alpha'], isInvited: true),
        const [
          RoomFolder(name: 'fun', unreadCount: 0),
          RoomFolder(name: 'Work', unreadCount: 0),
        ],
      );
      await change(_room('b', at: 2), const [
        RoomFolder(name: 'fun', unreadCount: 0),
        RoomFolder(name: 'Work', unreadCount: 0),
      ], isShownDifferently: false);
      await change(_room('a', at: 3), const []);

      expect(model.folderNameSorts, sorts);
    });

    test('has the shown rooms copied once when it is one of them, and not '
        'at all when the filters hide it', () async {
      await useRooms([
        for (var index = 0; index < 20; index++)
          _room('r$index', at: index, unreadCount: index.isEven ? 1 : 0),
      ]);
      var shown = model.shown;
      var copies = model.shownCopies;

      native.emitRoom(_room('r3', at: 3, isDirect: true));
      await pumpEventQueue();
      expect(model.shownCopies, copies, reason: 'nobody asked for them yet');
      expect(identical(model.shown, shown), isFalse);
      expect(identical(model.shown, model.shown), isTrue);
      expect(model.shownCopies, copies + 1);
      expect(shown[16].isDirect, isFalse, reason: 'a list handed out stays');
      expect(model.shown[16].isDirect, isTrue);

      model.toggleFilter(RoomListFilter.unread);
      shown = model.shown;
      copies = model.shownCopies;

      native.emitRoom(_room('r3', at: 50));
      native.emitRoom(_room('r5', at: 51, isDirect: true));
      await pumpEventQueue();

      expect(identical(model.shown, shown), isTrue);
      expect(model.shownCopies, copies);
    });

    test('enters and leaves what the search and the filters show', () async {
      await useRooms([_room('a', at: 3), _room('b', at: 2), _room('c', at: 1)]);
      model.toggleFilter(RoomListFilter.unread);
      expect(model.shown, isEmpty);
      final passes = model.wholeListPasses;

      native.emitRoom(_room('b', at: 2, unreadCount: 1));
      await pumpEventQueue();
      expect(_names(model.shown), ['b']);
      expect(model.shownIndexOf(_id('a')), isNull);

      native.emitRoom(_room('b', at: 2));
      await pumpEventQueue();
      expect(model.shown, isEmpty);
      expect(_names(model.listed), ['a', 'b', 'c']);
      expect(model.wholeListPasses, passes);
    });

    test('is put together with every other room while a change of the '
        'user is shown ahead of sync', () async {
      await useRooms([_room('a', at: 3), _room('b', at: 2)]);
      final answer = native.gates['set_room_priority'] = Completer<void>();
      final toggle = model.toggle(model.priority, _id('b'));
      final passes = model.wholeListPasses;

      native.emitRoom(_room('a', at: 3, unreadCount: 1));
      await pumpEventQueue();

      expect(model.wholeListPasses, passes + 1);
      expect(_names(model.shown), ['b', 'a']);
      answer.complete();
      await toggle;
    });

    test('that sync tells of for the first time is listed', () async {
      await useRooms([_room('a', at: 3)]);
      native.forgetRoomListChanges();

      native.emitRooms([_room('a', at: 3), _room('b', at: 9)]);
      await pumpEventQueue();

      expect(_names(model.shown), ['b', 'a']);
    });

    test('and is a space changes the space invites only', () async {
      await useRooms([_room('a'), _room('s', isSpace: true)]);
      final invitesBefore = model.spaceInvites;

      native.emitRoom(_room('a', unreadCount: 1));
      await pumpEventQueue();
      expect(identical(model.spaceInvites, invitesBefore), isTrue);

      native.emitRoom(_room('s', isSpace: true, isInvited: true));
      await pumpEventQueue();
      expect(_names(model.spaceInvites), ['s']);
      expect(_names(model.rooms), ['a']);
    });
  });

  group('a whole list', () {
    test('is told of before the listeners, and loading ends with it', () async {
      native = FakeNative();
      MeteorNative.instanceForTesting = native;
      model = RoomListModel(commands: Hub, events: HubEvents);
      addTearDown(model.dispose);
      final order = <String>[];
      model.onWholeListTaken = () => order.add('taken ${model.shown.length}');
      model.addListener(() => order.add('notified'));

      expect(model.start(), isFalse);
      expect(model.isLoading, isTrue);
      expect(model.filterCounts[RoomListFilter.unread], 0);

      native.emitRooms([_room('a')], wholeList: true);
      await pumpEventQueue();

      expect(model.isLoading, isFalse);
      expect(order, ['taken 1', 'notified']);
    });

    test('refresh takes rooms no event told of yet', () async {
      await useRooms([_room('a')]);

      native.setRooms([_room('a'), _room('b')]);
      expect(model.find(_id('b')), isNull);
      model.refresh();

      expect(model.find(_id('b')), isNotNull);
    });
  });

  group('the open room', () {
    test('reads as read whatever sync says, and loses its mark', () async {
      await useRooms([
        _room('a', at: 2, unreadCount: 4, unreadMentionsCount: 1),
        _room('b', at: 1, isMarkedUnread: true),
      ]);
      expect(model.waitingChatsCount, 2);

      model.markOpened(_id('a'));

      expect(model.openRoomId, _id('a'));
      expect(model.find(_id('a'))!.isUnread, isFalse);
      expect(model.waitingChatsCount, 1);
      expect(model.findServerRoom(_id('a'))!.unreadCount, 4);

      native.emitRoom(_room('a', at: 3, unreadCount: 5));
      await pumpEventQueue();

      expect(model.find(_id('a'))!.unreadCount, 0);
      expect(model.filterCounts[RoomListFilter.unread], 1);
    });

    test('drops out of a filter it no longer matches', () async {
      await useRooms([_room('a', unreadCount: 1), _room('b', unreadCount: 1)]);
      model.toggleFilter(RoomListFilter.unread);

      model.markOpened(_id('a'));

      expect(_names(model.shown), ['b']);
    });

    test('keeps reading as read once closed until sync next tells of any '
        'room', () async {
      await useRooms([_room('a', at: 2, unreadCount: 4), _room('b', at: 1)]);
      model.markOpened(_id('a'));

      model.markClosed();

      expect(model.openRoomId, isNull);
      expect(model.find(_id('a'))!.unreadCount, 0);
      final passes = model.wholeListPasses;

      native.emitRoom(_room('b', at: 1, unreadCount: 1));
      await pumpEventQueue();

      expect(model.find(_id('a'))!.unreadCount, 4);
      expect(model.waitingChatsCount, 2);
      expect(model.wholeListPasses, passes);
    });

    test('that another room takes the place of does likewise', () async {
      await useRooms([
        _room('a', unreadCount: 4),
        _room('b', unreadCount: 2),
        _room('c'),
      ]);
      model.markOpened(_id('a'));
      model.markOpened(_id('b'));
      expect(model.waitingChatsCount, 0);

      native.emitRoom(_room('c', unreadCount: 1));
      await pumpEventQueue();

      expect(model.find(_id('a'))!.unreadCount, 4);
      expect(model.find(_id('b'))!.unreadCount, 0);
      expect(model.waitingChatsCount, 2);
    });
  });

  group('a change ahead of sync', () {
    test('shows at once, takes no second write while under way, and stays '
        'until sync agrees', () async {
      await useRooms([_room('a', at: 2), _room('b', at: 1)]);
      final answer = native.gates['set_room_priority'] = Completer<void>();

      final toggle = model.toggle(model.priority, _id('b'));

      expect(_names(model.shown), ['b', 'a']);
      expect(model.priority.isPending(_id('b')), isTrue);
      expect(await model.toggle(model.priority, _id('b')), isNull);
      expect(native.argsOf('set_room_priority'), [
        {'roomId': _id('b'), 'priority': 'favourite'},
      ]);

      answer.complete();
      expect(await toggle, isNull);

      expect(model.priority.isPending(_id('b')), isFalse);
      expect(_names(model.shown), ['b', 'a'], reason: 'sync has not told yet');

      native.emitRoom(_room('b', at: 1, isPinned: true));
      await pumpEventQueue();
      native.emitRoom(_room('b', at: 1));
      await pumpEventQueue();

      expect(_names(model.shown), ['a', 'b'], reason: 'sync has the say again');
    });

    test(
      'is taken back when its write fails, which says what failed',
      () async {
        await useRooms([_room('a', at: 2), _room('b', at: 1)]);
        native.responses['set_room_priority'] = commandFailure('no');

        final failure = await model.toggle(
          model.priority,
          _id('b'),
          toggled: (_) => RoomPriority.lowPriority,
        );

        expect(failure!.value, RoomPriority.lowPriority);
        expect(failure.error.details, 'no');
        expect(model.find(_id('b'))!.priority, RoomPriority.normal);
        expect(model.priority.isPending(_id('b')), isFalse);
      },
    );

    test('of a room that is not there writes nothing', () async {
      await useRooms([_room('a')]);

      expect(await model.toggle(model.direct, _id('gone')), isNull);

      expect(native.commandNames, isNot(contains('set_room_direct')));
    });

    test('mutes to mentions only and back', () async {
      await useRooms([_room('a')]);

      await model.toggle(model.notificationMode, _id('a'));
      expect(
        model.find(_id('a'))!.notificationMode,
        RoomNotificationMode.mentionsOnly,
      );
      native.emitRoom(_room('a', notificationMode: 'mentionsOnly'));
      await pumpEventQueue();
      await model.toggle(model.notificationMode, _id('a'));

      expect(native.argsOf('set_room_notification_mode'), [
        {'roomId': _id('a'), 'mode': 'mentionsOnly'},
        {'roomId': _id('a'), 'mode': 'allMessages'},
      ]);
    });

    test('of the unread mark ends with the answer, as sync has it by '
        'then', () async {
      await useRooms([_room('a')]);

      await model.toggle(model.markedUnread, _id('a'));

      expect(model.find(_id('a'))!.isMarkedUnread, isFalse);
      expect(native.argsOf('set_room_marked_unread'), [
        {'roomId': _id('a'), 'unread': true},
      ]);
    });

    test('of the direct flag shows until sync brings it', () async {
      await useRooms([_room('a')]);

      await model.toggle(model.direct, _id('a'));
      expect(model.find(_id('a'))!.isDirect, isTrue);

      native.emitRoom(_room('a', isDirect: true));
      await pumpEventQueue();
      final passes = model.wholeListPasses;
      native.emitRoom(_room('a', isDirect: true, unreadCount: 1));
      await pumpEventQueue();

      expect(
        model.wholeListPasses,
        passes,
        reason: 'nothing is ahead any more',
      );
    });

    test('is forgotten with a room that is taken out', () async {
      await useRooms([
        _room('a', at: 2),
        _room('b', at: 1, folders: ['Work']),
      ]);
      await model.toggle(model.direct, _id('b'));

      model.remove(_id('b'));

      expect(_names(model.shown), ['a']);
      expect(_names(model.serverRooms), ['a']);
      expect(model.find(_id('b')), isNull);
      expect(model.folders, isEmpty);
      native.emitRoom(_room('a', at: 5));
      await pumpEventQueue();
      expect(_names(model.shown), ['a']);
    });

    test('nothing is put together after the model is disposed of', () async {
      native = FakeNative(rooms: [_room('a')]);
      MeteorNative.instanceForTesting = native;
      final model = RoomListModel(commands: Hub, events: HubEvents)..start();
      final answer = native.gates['set_room_direct'] = Completer<void>();
      final toggle = model.toggle(model.direct, _id('a'));
      final passes = model.wholeListPasses;

      model.dispose();
      answer.complete();

      expect(await toggle, isNull);
      expect(model.wholeListPasses, passes);
    });
  });

  group('favourite orders', () {
    test(
      'a moved favourite shows in its place at once and is written',
      () async {
        await useRooms([
          _room('one', isPinned: true, favouriteOrder: 0.25),
          _room('two', isPinned: true, favouriteOrder: 0.5),
          _room('three', isPinned: true, favouriteOrder: 0.75),
        ]);

        model.moveFavourite(model.shownFavourites, 2, 0);

        expect(_names(model.shown), ['three', 'one', 'two']);
        await pumpEventQueue();
        expect(native.argsOf('set_room_favourite_orders'), [
          {
            'orders': [
              {'roomId': _id('three'), 'order': 0.125},
            ],
          },
        ]);
      },
    );

    test('a failed write puts the favourite back and tells why', () async {
      await useRooms([
        _room('one', isPinned: true, favouriteOrder: 0.25),
        _room('two', isPinned: true, favouriteOrder: 0.5),
      ]);
      native.responses['set_room_favourite_orders'] = commandFailure('no');
      final failures = <String>[];
      model.onFavouriteOrdersFailed = (error) => failures.add(error.details);

      model.moveFavourite(model.shownFavourites, 1, 0);
      expect(_names(model.shown), ['two', 'one']);
      await pumpEventQueue();

      expect(_names(model.shown), ['one', 'two']);
      expect(failures, ['no']);
    });

    test('a move to where the favourite is writes nothing', () async {
      await useRooms([
        _room('one', isPinned: true, favouriteOrder: 0.25),
        _room('two', isPinned: true, favouriteOrder: 0.5),
      ]);

      model.moveFavourite(model.shownFavourites, 1, 1);
      await pumpEventQueue();

      expect(native.commandNames, isNot(contains('set_room_favourite_orders')));
    });
  });

  group('folder edits', () {
    test('a room put in a folder shows there until sync brings it', () async {
      await useRooms([
        _room('a'),
        _room('b', folders: ['Work']),
      ]);
      final answer = native.gates['set_room_folders'] = Completer<void>();

      final write = model.setRoomFolders(
        _id('a'),
        const RoomFolderChange(added: {'Fun'}),
      );

      expect(model.find(_id('a'))!.folders, ['Fun']);
      expect(model.folderNames, ['Fun', 'Work']);
      answer.complete();
      expect(await write, isNull);
      expect(native.argsOf('set_room_folders'), [
        {
          'roomId': _id('a'),
          'added': ['Fun'],
          'removed': <String>[],
        },
      ]);
      expect(model.find(_id('a'))!.folders, ['Fun']);
    });

    test('a failed edit is taken back', () async {
      await useRooms([_room('a')]);
      native.responses['set_room_folders'] = commandFailure('no');

      final error = await model.setRoomFolders(
        _id('a'),
        const RoomFolderChange(added: {'Fun'}),
      );

      expect(error!.details, 'no');
      expect(model.find(_id('a'))!.folders, isEmpty);
    });

    test('a saved folder is the one shown, with no filter', () async {
      await useRooms([_room('a', unreadCount: 1), _room('b')]);
      model.toggleFilter(RoomListFilter.unread);

      final error = await model.saveFolder(
        null,
        RoomFolderSave(
          name: 'Work',
          addedRoomIds: {_id('b')},
          removedRoomIds: const {},
        ),
        CommandCancellation(),
      );

      expect(error, isNull);
      expect(model.shownFolder, 'Work');
      expect(model.filters, isEmpty);
      expect(_names(model.shown), ['b']);
    });

    test('a folder that failed to save leaves what was shown', () async {
      await useRooms([_room('a', unreadCount: 1), _room('b')]);
      model.toggleFilter(RoomListFilter.unread);
      native.responses['save_room_folder'] = commandFailure('no');

      final error = await model.saveFolder(
        null,
        RoomFolderSave(
          name: 'Work',
          addedRoomIds: {_id('b')},
          removedRoomIds: const {},
        ),
        CommandCancellation(),
      );

      expect(error!.details, 'no');
      expect(model.shownFolder, isNull);
      expect(model.filters, {RoomListFilter.unread});
      expect(_names(model.shown), ['a']);
    });

    test('a deleted folder is gone at once, and every room shows', () async {
      await useRooms([
        _room('a', folders: ['Work']),
        _room('b'),
      ]);
      model.selectFolder('Work');
      final answer = native.gates['delete_room_folder'] = Completer<void>();

      final write = model.deleteFolder('Work');

      expect(model.folders, isEmpty);
      expect(_names(model.shown), ['a', 'b']);
      answer.complete();
      expect(await write, isNull);
      expect(native.argsOf('delete_room_folder'), [
        {'name': 'Work'},
      ]);
    });
  });

  test('the model reads the same as sorting, filtering and counting every '
      'room after each change', () async {
    final random = Random(995);
    const names = ['Work', 'Fun', 'Family'];
    Map<String, Object?> randomRoom(int index) {
      final kind = random.nextInt(10);
      return _room(
        'r$index',
        // Few distinct times, so that many rooms are not told apart.
        at: random.nextInt(4) == 0 ? null : random.nextInt(6),
        isInvited: kind == 0,
        isPinned: kind == 1 || kind == 2,
        isLowPriority: kind == 2 || kind == 3,
        favouriteOrder: kind == 1 && random.nextBool()
            ? random.nextInt(3) / 4
            : null,
        folders: [
          for (final name in names)
            if (random.nextInt(4) == 0) name,
        ],
        isDirect: random.nextBool(),
        isSpace: random.nextInt(12) == 0,
        unreadCount: random.nextInt(3),
        unreadMentionsCount: random.nextInt(5) == 0 ? 1 : 0,
        isMarkedUnread: random.nextInt(6) == 0,
        isOutdatedVersion: random.nextInt(15) == 0,
      );
    }

    var rooms = {
      for (var index = 0; index < 80; index++) index: randomRoom(index),
    };
    await useRooms(rooms.values.toList());
    // What the reference takes is what the test told Rust, not what the
    // model made of it: a room the model lost or misplaced on the way in
    // must not be lost or misplaced in the reference too.
    List<RoomSummary> told() => [
      for (final room in rooms.values) RoomSummary.fromJson(room),
    ];
    final reference = _WholeListEveryTime()..takeServerRooms(told());
    var nextIndex = rooms.length;

    void expectSame(String after) {
      List<String> ids(Iterable<RoomSummary> rooms) => [
        for (final room in rooms) room.id,
      ];
      expect(ids(model.shown), ids(reference.shown), reason: after);
      expect(ids(model.listed), ids(reference.listed), reason: after);
      expect(ids(model.rooms), ids(reference.rooms), reason: after);
      expect(
        [for (final room in model.rooms) room.isUnread],
        [for (final room in reference.rooms) room.isUnread],
        reason: after,
      );
      expect(model.folders, reference.folders, reason: after);
      expect(model.shownFolder, reference.shownFolder, reason: after);
      expect(model.filterCounts, reference.filterCounts, reason: after);
      expect(
        model.waitingChatsCount,
        reference.waitingChatsCount,
        reason: after,
      );
      for (final (index, room) in model.shown.indexed) {
        expect(model.shownIndexOf(room.id), index, reason: after);
      }
    }

    expectSame('start');
    var passesOfRoomChanges = 0;
    for (var step = 0; step < 600; step++) {
      final action = random.nextInt(20);
      final passes = model.wholeListPasses;
      switch (action) {
        case < 12:
          final index = rooms.keys.elementAt(random.nextInt(rooms.length));
          rooms[index] = randomRoom(index);
          native.emitRoom(rooms[index]);
          await pumpEventQueue();
          reference.takeServerRooms(told());
          passesOfRoomChanges += model.wholeListPasses - passes;
        case 12:
          rooms[nextIndex] = randomRoom(nextIndex);
          nextIndex++;
          native.emitRooms(rooms.values.toList());
          await pumpEventQueue();
          reference.takeServerRooms(told());
        case 13:
          rooms.remove(rooms.keys.elementAt(random.nextInt(rooms.length)));
          native.emitRooms(rooms.values.toList());
          await pumpEventQueue();
          reference.takeServerRooms(told());
        case 14:
          final query = ['', 'r1', 'R2 ', '7', 'none'][random.nextInt(5)];
          model.query = query;
          reference.query = query;
        case 15:
          final filter = RoomListFilter
              .values[random.nextInt(RoomListFilter.values.length)];
          model.toggleFilter(filter);
          reference.filters = RoomListFilter.toggle(reference.filters, filter);
          if (!reference.filters.every(
            (filter) => filter.combinesWithFolders,
          )) {
            reference.folder = null;
          }
        case 16:
          final folder = random.nextBool()
              ? null
              : names[random.nextInt(names.length)];
          model.selectFolder(folder);
          reference.folder = folder;
          if (folder != null) {
            reference.filters = {
              for (final filter in reference.filters)
                if (filter.combinesWithFolders) filter,
            };
          }
        case 17:
          final chats = [
            for (final room in rooms.values)
              if (room['isSpace'] != true) room['id']! as String,
          ];
          final roomId = chats[random.nextInt(chats.length)];
          model.markOpened(roomId);
          reference.open(roomId);
        case 18:
          // Sync tells the same rooms in another order, which is all that
          // places those of one time, and then of one room: its place is
          // among the others as they are told now.
          final shuffled = rooms.entries.toList()..shuffle(random);
          rooms = Map.fromEntries(shuffled);
          native.emitRooms(rooms.values.toList(), wholeList: true);
          await pumpEventQueue();
          reference.takeServerRooms(told());
          expectSame('step $step, the rooms in another order');
          final index = rooms.keys.elementAt(random.nextInt(rooms.length));
          rooms[index] = randomRoom(index);
          final passes = model.wholeListPasses;
          native.emitRoom(rooms[index]);
          await pumpEventQueue();
          reference.takeServerRooms(told());
          passesOfRoomChanges += model.wholeListPasses - passes;
        default:
          model.markClosed();
          reference.openRoomId = null;
      }
      expectSame('step $step, action $action');
      expect(
        [for (final room in model.serverRooms) room.id],
        [for (final room in rooms.values) room['id']],
        reason: 'step $step, action $action',
      );
    }
    expect(passesOfRoomChanges, 0);
  });
}
