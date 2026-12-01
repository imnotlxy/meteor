import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:meteor/models/json.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/generated/event_names.g.dart';
import 'package:meteor/services/native/meteor_native.dart';

/// What the room list of an account changed since the listeners last heard
/// of it.
class RoomListChange {
  RoomListChange._(
    this._rooms, {
    required this.changed,
    required this.isWholeList,
  });

  static final none = RoomListChange._(
    () => const [],
    changed: const [],
    isWholeList: false,
  );

  final List<RoomSummary> Function() _rooms;

  /// Every room, in the order of the room IDs. Put together only when asked
  /// for, as a change to a few rooms leaves most listeners with no need of it.
  List<RoomSummary> get rooms => _rooms();

  /// The rooms that read differently, when [isWholeList] is false.
  final List<RoomSummary> changed;

  /// Whether listeners are to take [rooms] as new: a room came or went, or
  /// they may have missed what came before.
  final bool isWholeList;
}

typedef _Row = ({int revision, RoomSummary room});

/// An account's room list, read synchronously from the room list snapshot
/// Rust keeps (`meteor_room_list_snapshot`), the way `NativeTimeline` reads a
/// timeline. Rust tells which rows changed since the revision read last, so
/// a new revision costs the rows it changed and nothing for the others.
class RoomListReader {
  RoomListReader._(this.accountId);

  /// By native layer, as tests set up a new one for each test.
  static final _byNative = Expando<Map<String?, RoomListReader>>();
  static final _endings = Expando<StreamSubscription<NativeEvent>>();

  /// The app events after which an account may have no room list any more.
  static const _accountEvents = {
    HubEventNames.loggedOut,
    HubEventNames.accountSwitching,
    HubEventNames.accountsChanged,
  };

  static Map<String?, RoomListReader> get _byAccount {
    final native = MeteorNative.instance;
    _endings[native] ??= native.events
        .where((event) => _accountEvents.contains(event.name))
        .listen((_) => _forgetEnded());
    return _byNative[native] ??= {};
  }

  /// The accounts whose rooms are held.
  @visibleForTesting
  static Iterable<String?> get accountsHeld => _byAccount.keys;

  /// The reader of [accountId]; `null` stands for no account and reads as
  /// none.
  static RoomListReader of(String? accountId) =>
      _byAccount[accountId] ??= RoomListReader._(accountId);

  /// Lets go of the rooms of accounts that ended: Rust no longer knows them,
  /// or they have no list of their own to read.
  static void _forgetEnded() {
    final readers = _byAccount.values.toList();
    for (final reader in readers) {
      if (reader._update() && reader._revision == 0) {
        _byAccount.remove(reader.accountId);
      }
    }
  }

  final String? accountId;

  int _revision = 0;
  Map<String, _Row> _rows = {};

  /// The room IDs in the order of the snapshot.
  List<String> _order = [];
  List<RoomSummary>? _rooms = const [];

  /// What [announce] has not told yet: the rooms that read differently, and
  /// whether listeners are to take the whole list.
  final Set<String> _unannounced = {};
  bool _announceWhole = true;

  /// The room list as it is now, `null` for an account Rust does not know.
  List<RoomSummary>? read() => _update() ? _allRooms() : null;

  List<RoomSummary> _allRooms() =>
      _rooms ??= List.unmodifiable(_order.map((id) => _rows[id]!.room));

  /// Takes what changed since the last read. False when Rust does not know
  /// the account, whose reader then goes.
  bool _update() {
    final rows = MeteorNative.instance.roomListRows(
      accountId,
      since: _revision,
    );
    if (rows == null) {
      _byAccount.remove(accountId);
      return false;
    }
    try {
      if (rows.revision != _revision) {
        if (rows.isWhole) {
          _takeWhole(rows);
        } else {
          _takeChanges(rows);
        }
        _revision = rows.revision;
      }
      return true;
    } finally {
      rows.release();
    }
  }

  void _takeWhole(RoomListRows rows) {
    final known = {for (final row in _rows.values) row.revision: row};
    final next = <String, _Row>{};
    final order = <String>[];
    for (var index = 0; index < rows.length; index++) {
      final row = known[rows.revisionAt(index)] ?? _decode(rows, index);
      next[row.room.id] = row;
      order.add(row.room.id);
    }
    _rows = next;
    _order = order;
    _rooms = null;
    _unannounced.clear();
    _announceWhole = true;
  }

  /// A room that came or went moves the others, so only then is the order
  /// put together again, from the indices of the rooms that came.
  void _takeChanges(RoomListRows rows) {
    final came = <({int index, String id})>[];
    for (final index in rows.changed) {
      final row = _decode(rows, index);
      final id = row.room.id;
      if (!_rows.containsKey(id)) {
        came.add((index: index, id: id));
      }
      _rows[id] = row;
      _unannounced.add(id);
      _rooms = null;
    }
    var went = false;
    for (final id in rows.removed) {
      went = _rows.remove(id) != null || went;
    }
    if (went) {
      _order.removeWhere((id) => !_rows.containsKey(id));
    }
    came.sort((a, b) => a.index.compareTo(b.index));
    for (final room in came) {
      _order.insert(room.index, room.id);
    }
    if (went || came.isNotEmpty) {
      _announceWhole = true;
      _rooms = null;
    }
  }

  static _Row _decode(RoomListRows rows, int index) => (
    revision: rows.revisionAt(index),
    room: RoomSummary.fromJson(rows.jsonAt(index) as JsonMap),
  );

  /// Reads the list and tells what changed since the last call, as the room
  /// list events do.
  RoomListChange announce({required bool wholeList}) {
    if (!_update()) {
      return RoomListChange.none;
    }
    final isWholeList = wholeList || _announceWhole;
    final changed = isWholeList
        ? const <RoomSummary>[]
        : [
            for (final id in _unannounced)
              if (_rows[id] case final row?) row.room,
          ];
    _unannounced.clear();
    _announceWhole = false;
    final rooms = isWholeList ? _allRooms() : null;
    return RoomListChange._(
      () => rooms ?? _allRooms(),
      changed: changed,
      isWholeList: isWholeList,
    );
  }
}
