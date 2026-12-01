import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/favourite_order.dart';
import 'package:meteor/pages/room_list/optimistic_room_field.dart';
import 'package:meteor/pages/room_list/room_folder_editor_page.dart';
import 'package:meteor/pages/room_list/room_folders.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_order.dart';
import 'package:meteor/pages/room_list/rooms_by_id.dart';
import 'package:meteor/services/native/hub.dart';

/// A write of an [OptimisticRoomField] that failed, with the value it was
/// to store.
typedef FailedRoomFieldWrite<T> = ({HubException error, T value});

/// The room list of one session: the rooms sync tells of, what the user
/// changed ahead of the server on top of them, and the chats the list shows
/// of them under its search, filters and folder, in its order, with the
/// counts its chips and badges show.
///
/// A room that reads differently takes its new place in the lists and
/// changes the counts by what it added or took away; nothing else is sorted,
/// filtered or counted again. Everything is put together anew only when a
/// room comes or goes, when the search or the filters change, and while a
/// change the user made is shown ahead of the server, as sync may then end
/// any of them.
///
/// The lists handed out are never changed afterwards: each change makes new
/// ones, so that whoever holds one can tell by identity that nothing moved.
class RoomListModel extends ChangeNotifier implements RoomsById {
  /// [commands] and [events] are those of the session whose rooms these are.
  RoomListModel({required this._commands, required this._events});

  final AccountCommands _commands;
  final AccountEventStreams _events;
  final PageCommands _tagWrites = PageCommands();
  StreamSubscription<List<RoomSummary>>? _wholeLists;
  StreamSubscription<RoomSummary>? _changedRooms;
  bool _isDisposed = false;

  /// Told once a whole list was taken in, before the listeners.
  VoidCallback? onWholeListTaken;

  /// Told of a room that reads differently, before the listeners.
  ValueChanged<RoomSummary>? onRoomChanged;

  /// Told why a batch of favourite orders was not stored.
  ValueChanged<HubException>? onFavouriteOrdersFailed;

  /// One field for pinning and low priority, as a room has at most one of
  /// them: the menu's two entries are two ways of toggling it.
  late final OptimisticRoomField<RoomPriority> priority = OptimisticRoomField(
    read: (room) => room.priority,
    apply: (room, priority) => room.copyWith(
      isPinned: priority == RoomPriority.favourite,
      isLowPriority: priority == RoomPriority.lowPriority,
    ),
    toggled: (priority) => priority == RoomPriority.favourite
        ? RoomPriority.normal
        : RoomPriority.favourite,
    write: (roomId, priority) => _tagWrites.run(
      (cancellation) => _commands.setRoomPriority(
        roomId,
        priority,
        cancellation: cancellation,
      ),
    ),
    failureMessage: (l10n, priority) => priority == RoomPriority.lowPriority
        ? l10n.roomListLowPriorityFailed
        : l10n.roomListPinFailed,
  );

  late final OptimisticRoomField<bool> direct = OptimisticRoomField(
    read: (room) => room.isDirect,
    apply: (room, isDirect) => room.copyWith(isDirect: isDirect),
    toggled: (isDirect) => !isDirect,
    write: _commands.setRoomDirect,
    failureMessage: (l10n, _) => l10n.roomListDirectFlagFailed,
  );

  /// Muting from the list only quiets a room to mentions; silencing it fully
  /// is a deliberate choice left to the room details page.
  late final OptimisticRoomField<RoomNotificationMode> notificationMode =
      OptimisticRoomField(
        read: (room) => room.notificationMode,
        apply: (room, mode) => room.copyWith(notificationMode: mode),
        toggled: (mode) => mode == RoomNotificationMode.allMessages
            ? RoomNotificationMode.mentionsOnly
            : RoomNotificationMode.allMessages,
        write: _commands.setRoomNotificationMode,
        failureMessage: (l10n, _) => l10n.roomNotificationModeSaveFailed,
      );

  /// Only flips the room's own mark; its unread counts and read receipts stay
  /// as they are.
  late final OptimisticRoomField<bool> markedUnread = OptimisticRoomField(
    read: (room) => room.isMarkedUnread,
    apply: (room, isMarkedUnread) =>
        room.copyWith(isMarkedUnread: isMarkedUnread),
    toggled: (isMarkedUnread) => !isMarkedUnread,
    write: _commands.setRoomMarkedUnread,
    failureMessage: (l10n, _) => l10n.roomListMarkUnreadFailed,
    isSyncedOnAnswer: true,
  );

  late final List<OptimisticRoomField<Object>> _fields = [
    priority,
    direct,
    notificationMode,
    markedUnread,
  ];

  late final FavouriteOrderWrites _favouriteOrders = FavouriteOrderWrites(
    write: (orders) => _tagWrites.run(
      (cancellation) =>
          _commands.setRoomFavouriteOrders(orders, cancellation: cancellation),
    ),
    onWritten: _onFavouriteOrdersWritten,
  );
  final RoomFolderEdits _folderEdits = RoomFolderEdits();

  bool _isLoading = true;

  /// Every room and space as sync has them, in the order it tells them.
  List<RoomSummary> _serverRooms = [];
  Map<String, int> _serverIndexById = {};

  /// The chats of [_serverRooms] as the list shows them, by their ID.
  Map<String, RoomSummary> _roomsById = {};

  /// The chats [isListedRoom], in the list's order.
  List<RoomSummary> _listed = [];

  /// Those of [_listed] the search, the filters and the folder leave.
  List<RoomSummary> _shown = [];

  List<RoomSummary>? _serverRoomsHandedOut;
  List<RoomSummary>? _roomsHandedOut;
  List<RoomSummary>? _listedHandedOut;
  List<RoomSummary>? _shownHandedOut;
  List<RoomSummary>? _spaceInvites;

  String _query = '';
  String _normalizedQuery = '';
  Set<RoomListFilter> _filters = const {};
  String? _folder;
  String? _shownFolder;
  String? _openRoomId;

  /// The rooms that still read as read from when their chat was open, which
  /// lasts until sync next tells of any room.
  final Set<String> _readSinceOpen = {};

  final Map<String, int> _folderRooms = {};
  final Map<String, int> _folderUnreadRooms = {};

  /// The names of the folders, in their order.
  List<String> _folderNames = [];

  /// The folders as handed out, made anew only once a folder came or went
  /// or counts another number of unread rooms.
  List<RoomFolder> _folders = const [];
  final Map<RoomListFilter, int> _filterCounts = RoomListFilter.countsOf(
    const [],
  );
  Map<RoomListFilter, int>? _filterCountsHandedOut;
  int _waitingChats = 0;

  /// How often every room was sorted, filtered and counted anew, for tests
  /// to tell that a change took the short way.
  @visibleForTesting
  int wholeListPasses = 0;

  /// How often the names of all folders were sorted, for tests to tell that
  /// a room's change left them as they were.
  @visibleForTesting
  int folderNameSorts = 0;

  /// How often the rooms the list shows were copied to hand them out, for
  /// tests to tell which changes cost that.
  @visibleForTesting
  int shownCopies = 0;

  /// Starts following the session's room list; true when it has one
  /// already.
  bool start() {
    _wholeLists = _events.roomList.listen(_takeWholeList);
    _changedRooms = _events.roomSummary.listen(_takeChangedRoom);
    final rooms = _commands.roomList();
    if (rooms == null) {
      return false;
    }
    _isLoading = false;
    _serverRooms = List.of(rooms);
    _putTogether();
    return true;
  }

  @override
  void dispose() {
    _isDisposed = true;
    _tagWrites.cancelAll();
    unawaited(_wholeLists?.cancel());
    unawaited(_changedRooms?.cancel());
    super.dispose();
  }

  /// False once sync has told of the rooms, even of none.
  bool get isLoading => _isLoading;

  /// Every room and space as sync has them, without what the user changed
  /// ahead of it.
  List<RoomSummary> get serverRooms =>
      _serverRoomsHandedOut ??= List.unmodifiable(_serverRooms);

  /// Every chat, listed or not, in the order sync tells them. Spaces are
  /// reached through the Spaces destination, so they are never among them.
  List<RoomSummary> get rooms => _roomsHandedOut ??= List.unmodifiable([
    for (final room in _serverRooms) ?_roomsById[room.id],
  ]);

  /// Every chat the list can show, in its order, whatever the search and
  /// the filters hide.
  List<RoomSummary> get listed =>
      _listedHandedOut ??= List.unmodifiable(_listed);

  /// The chats the list shows, in its order. Copied once after a change to
  /// them: whoever holds the list from before, like the rows following
  /// where each room moved from or a favourite being dragged, keeps the
  /// rooms and the order it was handed.
  List<RoomSummary> get shown => _shownHandedOut ??= _copyShown();

  List<RoomSummary> _copyShown() {
    shownCopies++;
    return List.unmodifiable(_shown);
  }

  bool get hasListedRooms => _listed.isNotEmpty;

  /// The index of [roomId] in [shown], or null when it is not shown.
  int? shownIndexOf(String roomId) {
    final room = _roomsById[roomId];
    if (room == null) {
      return null;
    }
    final index = _lowerBound(_shown, room);
    return index < _shown.length && identical(_shown[index], room)
        ? index
        : null;
  }

  @override
  RoomSummary? find(String roomId) => _roomsById[roomId];

  /// The room or space [roomId] as sync has it.
  RoomSummary? findServerRoom(String roomId) =>
      switch (_serverIndexById[roomId]) {
        final index? => _serverRooms[index],
        null => null,
      };

  /// A joined room or space by its ID or one of its aliases.
  RoomSummary? joinedRoomFor(String roomIdOrAlias) {
    for (final room in _serverRooms) {
      if (!room.isInvited &&
          (room.id == roomIdOrAlias || room.aliases.contains(roomIdOrAlias))) {
        return room;
      }
    }
    return null;
  }

  List<RoomSummary> get spaceInvites => _spaceInvites ??= List.unmodifiable(
    _serverRooms.where((room) => room.isSpace && room.isInvited),
  );

  /// The search as typed; the list is narrowed to the rooms whose name has
  /// it.
  String get query => _query;

  set query(String query) {
    if (query == _query) {
      return;
    }
    _query = query;
    _normalizedQuery = query.trim().toLowerCase();
    _countFilters();
    _refilter();
    notifyListeners();
  }

  Set<RoomListFilter> get filters => _filters;

  /// Picks [filter] or, when it is picked, lets go of it. Filters that take
  /// no folder let go of the chosen one.
  void toggleFilter(RoomListFilter filter) {
    _filters = RoomListFilter.toggle(_filters, filter);
    if (!_filters.every((filter) => filter.combinesWithFolders)) {
      _folder = null;
    }
    _refilter();
    notifyListeners();
  }

  /// Narrows the list to custom folder [folder] along with [filters], or to
  /// no folder.
  void selectFolder(String? folder) {
    _folder = folder;
    if (folder != null) {
      _filters = {..._filters.where((filter) => filter.combinesWithFolders)};
    }
    _refilter();
    notifyListeners();
  }

  /// The chosen folder while it exists; once its last room leaves it, here
  /// or on another device, every room shows again.
  String? get shownFolder => _shownFolder;

  /// Whether the list shows every listed room.
  bool get isUnfiltered =>
      _filters.isEmpty && _shownFolder == null && _query.trim().isEmpty;

  /// The custom folders of the listed rooms, in the order of their names.
  List<RoomFolder> get folders => _folders;

  List<String> get folderNames => List.of(_folderNames);

  /// The chats that can go in a folder, in the order the list shows them.
  List<RoomSummary> get folderCandidates => [
    for (final room in _listed)
      if (!room.isInvited) room,
  ];

  /// How many of the rooms the search leaves each counted filter would
  /// show.
  Map<RoomListFilter, int> get filterCounts =>
      _filterCountsHandedOut ??= Map.unmodifiable(_filterCounts);

  /// The chats that wait for the user, with unread messages or an invite.
  int get waitingChatsCount => _waitingChats;

  /// The room whose chat is open, which reads as read whatever sync says.
  String? get openRoomId => _openRoomId;

  /// [roomId]'s chat opens: the room shows as read from now on, and loses
  /// the mark the user may just have set.
  void markOpened(String roomId) {
    if (_openRoomId case final previous?) {
      _readSinceOpen.add(previous);
    }
    _openRoomId = roomId;
    markedUnread.dropOverride(roomId);
    final room = _roomsById[roomId];
    if (room != null) {
      _replace(room, _readLocally(room));
    }
    notifyListeners();
  }

  /// The open chat closed. Its room keeps showing as read until sync next
  /// tells of a room.
  void markClosed() {
    if (_openRoomId case final closed?) {
      _readSinceOpen.add(closed);
    }
    _openRoomId = null;
    notifyListeners();
  }

  /// Takes the room list as it is now, which the room list events may not
  /// have told of yet.
  void refresh() {
    final rooms = _commands.roomList();
    if (rooms != null) {
      _takeWholeList(rooms);
    }
  }

  /// Takes [roomId] out at once, as leaving it succeeded, rather than with
  /// the next sync.
  void remove(String roomId) {
    for (final field in _fields) {
      field.forget(roomId);
    }
    _folderEdits.forget(roomId);
    final room = _roomsById[roomId];
    if (room != null) {
      _replace(room, null);
    }
    final index = _serverIndexById[roomId];
    if (index != null) {
      _serverRooms.removeAt(index);
      _indexServerRooms();
      _serverRoomsChanged();
    }
    notifyListeners();
  }

  /// Changes [field] of [roomId] to the other of its values, or to what
  /// [toggled] makes of it for a field the menu changes in more than one
  /// way, and shows that until sync does. Resolves to the failure when the
  /// write failed, which took the change back.
  Future<FailedRoomFieldWrite<T>?> toggle<T extends Object>(
    OptimisticRoomField<T> field,
    String roomId, {
    T Function(T value)? toggled,
  }) async {
    if (field.isPending(roomId)) {
      return null;
    }
    final room = find(roomId);
    if (room == null) {
      return null;
    }

    final value = (toggled ?? field.toggled)(field.read(room));
    field.begin(roomId, value);
    _putTogetherAndNotify();
    HubException? error;
    try {
      await field.write(roomId, value);
    } on HubException catch (exception) {
      error = exception;
    }
    if (_isDisposed) {
      return null;
    }

    if (error != null || field.isSyncedOnAnswer) {
      field.forget(roomId);
    } else {
      field.awaitSync(roomId);
      _removeSyncedOverrides();
    }
    _putTogetherAndNotify();
    return error == null ? null : (error: error, value: value);
  }

  /// Tells the server that the chat that opens is no longer marked unread:
  /// the chat sends no read receipt, which clears the mark too, while its
  /// timeline is empty. A failure is not shown: the room keeps its mark and
  /// shows it again once it is closed.
  Future<void> clearMarkedUnread(String roomId) async {
    try {
      await _commands.setRoomMarkedUnread(roomId, false);
    } on HubException {
      return;
    }
  }

  /// Where the favourites are among [rows] when they can be reordered: only
  /// while every room is listed, as their order is among all of them, and
  /// only once there are two to put in order. They follow the invites.
  ({int start, int end})? reorderableFavouritesRange(List<RoomSummary> rows) {
    if (!isUnfiltered) {
      return null;
    }
    // The invites lead the list and the favourites follow them, so nothing
    // past the first other room needs a look.
    var start = 0;
    while (start < rows.length && rows[start].isInvited) {
      start++;
    }
    var end = start;
    while (end < rows.length && isFavouriteRow(rows[end])) {
      end++;
    }
    return end - start > 1 ? (start: start, end: end) : null;
  }

  static bool isFavouriteRow(RoomSummary room) =>
      !room.isInvited && room.isPinned;

  /// The favourites the list shows, in its order.
  List<RoomSummary> get shownFavourites =>
      _shown.where(isFavouriteRow).toList();

  /// Moves the favourite at [from] in [favourites], which are in their
  /// shown order, to [to], counted with the row taken out.
  void moveFavourite(List<RoomSummary> favourites, int from, int to) {
    if (from == to) {
      return;
    }
    final orders = favouriteOrderWrites(favourites, from, to);
    if (orders.isEmpty) {
      return;
    }
    _favouriteOrders.move(orders, _serverRooms);
    _putTogetherAndNotify();
  }

  void _onFavouriteOrdersWritten(HubException? error) {
    if (_isDisposed) {
      return;
    }
    _favouriteOrders.removeSynced(_serverRooms);
    _putTogetherAndNotify();
    if (error != null) {
      onFavouriteOrdersFailed?.call(error);
    }
  }

  /// Puts [roomId] in the folders [added] and takes it out of those
  /// [removed], resolving to why that failed.
  Future<HubException?> setRoomFolders(String roomId, RoomFolderChange change) {
    return writeFolders(
      {roomId: change},
      () => _tagWrites.run(
        (cancellation) => _commands.setRoomFolders(
          roomId,
          added: change.added.toList(),
          removed: change.removed.toList(),
          cancellation: cancellation,
        ),
      ),
    );
  }

  /// Stores a folder as its editor [save]s it, [previousName] being the
  /// name it had. The folder saved is shown, so the user sees what it now
  /// holds; a failed save goes back to what was shown.
  Future<HubException?> saveFolder(
    String? previousName,
    RoomFolderSave save,
    CommandCancellation cancellation,
  ) async {
    final previousFolder = _folder;
    final previousFilters = _filters;
    _folder = save.name;
    _filters = const {};
    final error = await writeFolders(
      roomFolderChanges(
        rooms,
        previousName: previousName,
        name: save.name,
        addedRoomIds: save.addedRoomIds,
        removedRoomIds: save.removedRoomIds,
      ),
      () => _commands.saveRoomFolder(
        previousName: previousName,
        name: save.name,
        addedRoomIds: save.addedRoomIds.toList(),
        removedRoomIds: save.removedRoomIds.toList(),
        cancellation: cancellation,
      ),
    );
    if (!_isDisposed && error != null) {
      _folder = previousFolder;
      _filters = previousFilters;
      _refilter();
      notifyListeners();
    }
    return error;
  }

  /// Takes every room out of folder [name], resolving to why that failed.
  Future<HubException?> deleteFolder(String name) {
    if (_folder == name) {
      _folder = null;
    }
    return writeFolders(
      roomFolderChanges(rooms, previousName: name),
      () => _tagWrites.run(
        (cancellation) =>
            _commands.deleteRoomFolder(name, cancellation: cancellation),
      ),
    );
  }

  /// Shows [changes] until [write] has stored them and sync brought them
  /// back, or until it failed, resolving to why.
  @visibleForTesting
  Future<HubException?> writeFolders(
    Map<String, RoomFolderChange> changes,
    Future<void> Function() write,
  ) async {
    final edit = _folderEdits.begin(changes);
    _putTogetherAndNotify();
    HubException? error;
    try {
      await write();
    } on HubException catch (exception) {
      error = exception;
    }
    if (!_isDisposed) {
      _folderEdits.finish(edit, failed: error != null);
      _removeSyncedOverrides();
      _putTogetherAndNotify();
    }
    return error;
  }

  void _takeWholeList(List<RoomSummary> serverRooms) {
    if (_isDisposed) {
      return;
    }
    _isLoading = false;
    _serverRooms = List.of(serverRooms);
    _removeSyncedOverrides();
    _putTogether();
    onWholeListTaken?.call();
    notifyListeners();
  }

  void _takeChangedRoom(RoomSummary serverRoom) {
    _isLoading = false;
    final index = _serverIndexById[serverRoom.id];
    final before = index == null ? null : _serverRooms[index];
    if (index == null) {
      _serverIndexById[serverRoom.id] = _serverRooms.length;
      _serverRooms.add(serverRoom);
    } else {
      _serverRooms[index] = serverRoom;
    }
    _serverRoomsChanged(
      spacesChanged: serverRoom.isSpace || (before?.isSpace ?? false),
    );
    if (_showsChangesAheadOfSync) {
      // Sync may have caught up with any of them, or overruled it.
      _removeSyncedOverrides();
      _putTogether();
    } else {
      _replace(
        _roomsById[serverRoom.id],
        serverRoom.isSpace ? null : _readLocallyIfOpen(serverRoom),
      );
      for (final roomId in _readSinceOpen) {
        final chat = _roomsById[roomId];
        final index = _serverIndexById[roomId];
        if (chat != null && index != null) {
          _replace(chat, _readLocallyIfOpen(_serverRooms[index]));
        }
      }
      _readSinceOpen.clear();
    }
    onRoomChanged?.call(serverRoom);
    notifyListeners();
  }

  bool get _showsChangesAheadOfSync =>
      !_favouriteOrders.isEmpty ||
      !_folderEdits.isEmpty ||
      _fields.any((field) => !field.isEmpty);

  void _removeSyncedOverrides() {
    _favouriteOrders.removeSynced(_serverRooms);
    _folderEdits.removeSynced(_serverRooms);
    for (final field in _fields) {
      field.removeSynced(_serverRooms);
    }
  }

  void _serverRoomsChanged({bool spacesChanged = true}) {
    _serverRoomsHandedOut = null;
    _roomsHandedOut = null;
    if (spacesChanged) {
      _spaceInvites = null;
    }
  }

  void _indexServerRooms() {
    _serverIndexById = {
      for (final (index, room) in _serverRooms.indexed) room.id: index,
    };
  }

  void _putTogetherAndNotify() {
    _putTogether();
    notifyListeners();
  }

  /// Makes the chats, the lists and the counts anew from the server's rooms
  /// and what the user changed ahead of it.
  void _putTogether() {
    wholeListPasses++;
    _readSinceOpen.clear();
    _indexServerRooms();
    _serverRoomsChanged();
    final chats = _serverRooms
        .where((room) => !room.isSpace)
        .toList(growable: false);
    final shownChats = markedUnread.applyTo(
      notificationMode.applyTo(
        direct.applyTo(
          _folderEdits.apply(_favouriteOrders.apply(priority.applyTo(chats))),
        ),
      ),
    );
    _roomsById = {
      for (final room in shownChats) room.id: _readLocallyIfOpen(room),
    };
    _listed = _roomsById.values.where(isListedRoom).toList()..sort(_compare);
    _listedHandedOut = null;
    _waitingChats = _listed.where(_isWaiting).length;
    _countFolders();
    _countFilters();
    _refilter();
  }

  void _countFilters() {
    _filterCounts
      ..clear()
      ..addAll(RoomListFilter.countsOf(_listed.where(_matchesSearch)));
    _filterCountsHandedOut = null;
  }

  /// The open room follows the filter like any other: once reading it drops
  /// it out, it leaves the list while its chat stays open.
  void _refilter() {
    _shownFolder = _existingFolder;
    _shown = _listed.where(_isShown).toList();
    _shownHandedOut = null;
  }

  String? get _existingFolder =>
      _folder != null && _folderRooms.containsKey(_folder) ? _folder : null;

  /// Puts [after] where [before] was among the chats, in the lists and in
  /// the counts; either may be null for a room that came or went.
  void _replace(RoomSummary? before, RoomSummary? after) {
    if (identical(before, after)) {
      return;
    }
    _roomsHandedOut = null;
    final wasListed = before != null && isListedRoom(before);
    final wasShown = wasListed && _isShown(before);
    if (wasListed) {
      _listed.removeAt(_lowerBound(_listed, before));
      _count(before, -1);
    }
    final isListed = after != null && isListedRoom(after);
    _moveBetweenFolders(wasListed ? before : null, isListed ? after : null);
    if (wasShown) {
      _shown.removeAt(_lowerBound(_shown, before));
    }
    if (after == null) {
      _roomsById.remove(before!.id);
    } else {
      _roomsById[after.id] = after;
    }
    if (isListed) {
      _listed.insert(_lowerBound(_listed, after), after);
      _count(after, 1);
    }
    if (wasListed || isListed) {
      _listedHandedOut = null;
    }
    if (_existingFolder != _shownFolder) {
      // The chosen folder came or went with the room, and with it a filter.
      _refilter();
      return;
    }
    final isShown = isListed && _isShown(after);
    if (isShown) {
      _shown.insert(_lowerBound(_shown, after), after);
    }
    if (wasShown || isShown) {
      _shownHandedOut = null;
    }
  }

  void _count(RoomSummary room, int by) {
    if (_isWaiting(room)) {
      _waitingChats += by;
    }
    if (_matchesSearch(room)) {
      for (final filter in _filterCounts.keys) {
        if (filter.matches(room)) {
          _filterCounts[filter] = _filterCounts[filter]! + by;
          _filterCountsHandedOut = null;
        }
      }
    }
  }

  /// Counts the folders of every listed room anew.
  void _countFolders() {
    _folderRooms.clear();
    _folderUnreadRooms.clear();
    for (final room in _listed) {
      for (final folder in _foldersOf(room)) {
        _folderRooms[folder] = (_folderRooms[folder] ?? 0) + 1;
        if (room.isUnread) {
          _folderUnreadRooms[folder] = (_folderUnreadRooms[folder] ?? 0) + 1;
        }
      }
    }
    folderNameSorts++;
    _folderNames = _folderRooms.keys.toList()..sort(compareRoomFolderNames);
    _handOutFolders();
  }

  /// Takes the listed room [before] out of its folders and puts [after] in
  /// its own, either being null for a room that is not listed. Only a
  /// folder that comes or goes with the room changes the names, each at its
  /// place, and only one that counts another number of unread rooms
  /// changes what is handed out: a room that stays in its folders as read
  /// or unread as it was changes nothing.
  void _moveBetweenFolders(RoomSummary? before, RoomSummary? after) {
    final from = _foldersOf(before);
    final to = _foldersOf(after);
    if (from.isEmpty && to.isEmpty) {
      return;
    }
    final rooms = <String, int>{};
    final unreadRooms = <String, int>{};
    void count(RoomSummary room, List<String> folders, int by) {
      for (final folder in folders) {
        rooms[folder] = (rooms[folder] ?? 0) + by;
        unreadRooms[folder] =
            (unreadRooms[folder] ?? 0) + (room.isUnread ? by : 0);
      }
    }

    if (before != null) {
      count(before, from, -1);
    }
    if (after != null) {
      count(after, to, 1);
    }
    var isShownDifferently = false;
    for (final MapEntry(key: folder, value: by) in rooms.entries) {
      final unreadBy = unreadRooms[folder]!;
      final had = _folderRooms[folder];
      final has = (had ?? 0) + by;
      if (has == 0) {
        _folderRooms.remove(folder);
        _folderUnreadRooms.remove(folder);
        _folderNames.removeAt(_folderNameIndex(folder));
        isShownDifferently = true;
        continue;
      }
      _folderRooms[folder] = has;
      if (had == null) {
        _folderNames.insert(_folderNameIndex(folder), folder);
        isShownDifferently = true;
      }
      if (unreadBy != 0) {
        _folderUnreadRooms[folder] =
            (_folderUnreadRooms[folder] ?? 0) + unreadBy;
        isShownDifferently = true;
      }
    }
    if (isShownDifferently) {
      _handOutFolders();
    }
  }

  /// As [roomFoldersOf] counts: an invite is in no folder yet.
  static List<String> _foldersOf(RoomSummary? room) =>
      room == null || room.isInvited ? const [] : room.folders;

  /// Where [name] is or belongs among the names of the folders.
  int _folderNameIndex(String name) {
    var low = 0;
    var high = _folderNames.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (compareRoomFolderNames(_folderNames[middle], name) < 0) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  void _handOutFolders() {
    _folders = List.unmodifiable([
      for (final name in _folderNames)
        RoomFolder(name: name, unreadCount: _folderUnreadRooms[name] ?? 0),
    ]);
  }

  static bool _isWaiting(RoomSummary room) => room.isInvited || room.isUnread;

  bool _matchesSearch(RoomSummary room) =>
      roomMatchesQuery(room, _normalizedQuery);

  bool _isShown(RoomSummary room) =>
      _matchesSearch(room) &&
      RoomListFilter.matchAll(_filters, room) &&
      (_shownFolder == null || room.folders.contains(_shownFolder));

  RoomSummary _readLocallyIfOpen(RoomSummary room) =>
      room.id == _openRoomId ? _readLocally(room) : room;

  /// The same room for the same [room], so that the open room stays the
  /// one it was when every room is put together anew.
  RoomSummary _readLocally(RoomSummary room) {
    final last = _lastReadLocally;
    if (last != null && identical(last.room, room)) {
      return last.read;
    }
    final read = room.copyWith(
      unreadCount: 0,
      unreadMentionsCount: 0,
      isMarkedUnread: false,
    );
    _lastReadLocally = (room: room, read: read);
    return read;
  }

  ({RoomSummary room, RoomSummary read})? _lastReadLocally;

  /// The list's order, with the order sync tells the rooms in for those it
  /// does not tell apart, so that every room has one place.
  int _compare(RoomSummary a, RoomSummary b) {
    final byList = compareListedRooms(a, b);
    return byList != 0
        ? byList
        : _serverIndexById[a.id]!.compareTo(_serverIndexById[b.id]!);
  }

  /// Where [room] is or belongs in [sorted].
  int _lowerBound(List<RoomSummary> sorted, RoomSummary room) {
    var low = 0;
    var high = sorted.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (_compare(sorted[middle], room) < 0) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }
}
