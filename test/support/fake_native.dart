import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meteor/services/native/meteor_native.dart';

/// Computes a command's answer from its arguments when the command arrives.
typedef FakeAnswer = FutureOr<Object?> Function(Map<String, Object?> args);

/// A command [FakeNative] received.
typedef FakeCommand = ({
  String name,
  Map<String, Object?> args,
  Uint8List? payload,
  String? accountId,
});

/// A command Rust answered with [value].
NativeCommandResult commandAnswer(Object? value) => NativeCommandResult(
  ok: true,
  error: null,
  json: jsonEncode(value),
  bytes: null,
);

/// A command Rust refused with [error], and with [errorCode] when it knows
/// the kind of failure.
NativeCommandResult commandFailure(String error, [String? errorCode]) =>
    NativeCommandResult(
      ok: false,
      error: error,
      json: null,
      bytes: null,
      errorCode: errorCode,
    );

/// Stands in for Rust in tests: answers commands from [responses], holds them
/// back at [gates], records them in [commands] and delivers [emit]ted events.
class FakeNative extends MeteorNative with FakeRoomLists {
  /// Commands without a response succeed with no value, or fail when
  /// [failUnanswered] is set; [logsOut] makes `logout` emit `logged_out`.
  FakeNative({
    Map<String, Object?> responses = const {},
    List<Object?>? rooms,
    this.failUnanswered = false,
    this.logsOut = false,
  }) : responses = {...responses},
       super.forTesting() {
    if (rooms != null) {
      setRooms(rooms);
    }
  }

  /// By command name: a JSON-encodable value, a [FakeAnswer], or a
  /// [NativeCommandResult] returned as is.
  final Map<String, Object?> responses;

  /// Holds back the named command until completed; it is answered after.
  final Map<String, Completer<void>> gates = {};

  final List<FakeCommand> commands = [];

  final bool failUnanswered;
  final bool logsOut;

  static const ok = NativeCommandResult(
    ok: true,
    error: null,
    json: null,
    bytes: null,
  );

  static const notFaked = NativeCommandResult(
    ok: false,
    error: 'not faked',
    json: null,
    bytes: null,
  );

  /// How many listen to [events] now, by which a test tells whether
  /// something went on listening after it should have ended.
  int get eventListenerCount => _eventListeners.length;

  /// Where in the app each of them started to listen, for a test to say
  /// which one is left.
  List<String> get eventListenerOrigins => [
    for (final started in _eventListeners.values)
      started
          .toString()
          .split('\n')
          .where((frame) => frame.contains('package:meteor/'))
          .where((frame) => !frame.contains('/services/native/'))
          .take(2)
          .map((frame) => frame.replaceFirst(RegExp(r'^#\d+\s+'), ''))
          .join(' < '),
  ];
  final Map<Object, StackTrace> _eventListeners = {};

  @override
  Stream<NativeEvent> get events => _CountedStream(
    super.events,
    onListen: (subscription) =>
        _eventListeners[subscription] = StackTrace.current,
    onCancel: _eventListeners.remove,
  );

  /// Delivers an event the way Rust does, for [accountId] or the whole app.
  @override
  void emit(String name, [Object? payload, String? accountId]) =>
      dispatch([1, name, jsonEncode(payload), accountId]);

  List<String> get commandNames => [for (final c in commands) c.name];

  List<Map<String, Object?>> argsOf(String name) => [
    for (final c in commands)
      if (c.name == name) c.args,
  ];

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) {
    commands.add((
      name: name,
      args: args,
      payload: payload,
      accountId: accountId,
    ));
    return onCommand(name, args, payload);
  }

  /// Override to answer some commands by hand; call `super` for the rest.
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    await gates[name]?.future;
    if (logsOut && name == 'logout') emit('logged_out');
    return answer(name, args);
  }

  /// The result [responses] give for [name] with [args].
  Future<NativeCommandResult> answer(
    String name,
    Map<String, Object?> args,
  ) async {
    if (!responses.containsKey(name)) {
      if (failUnanswered) return notFaked;
      if (!_startupAnswers.containsKey(name)) return ok;
    }
    var value = responses[name] ?? _startupAnswers[name];
    if (value is FakeAnswer) value = await value(args);
    return switch (value) {
      NativeCommandResult() => value,
      null => ok,
      _ => NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode(value),
        bytes: null,
      ),
    };
  }
}

/// [Stream.listen]s to its source as is, and tells of each subscription's
/// start and end.
class _CountedStream<T> extends StreamView<T> {
  _CountedStream(
    super.stream, {
    required this.onListen,
    required this.onCancel,
  });

  final void Function(Object subscription) onListen;
  final void Function(Object subscription) onCancel;

  @override
  StreamSubscription<T> listen(
    void Function(T value)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final subscription = _CountedSubscription(
      super.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      ),
      onCancel,
    );
    onListen(subscription);
    return subscription;
  }
}

class _CountedSubscription<T> implements StreamSubscription<T> {
  _CountedSubscription(this._inner, this._onCancel);

  final StreamSubscription<T> _inner;
  final void Function(Object subscription) _onCancel;
  bool _isCancelled = false;

  @override
  Future<void> cancel() {
    if (!_isCancelled) {
      _isCancelled = true;
      _onCancel(this);
    }
    return _inner.cancel();
  }

  @override
  void onData(void Function(T data)? handleData) => _inner.onData(handleData);

  @override
  void onError(Function? handleError) => _inner.onError(handleError);

  @override
  void onDone(void Function()? handleDone) => _inner.onDone(handleDone);

  @override
  void pause([Future<void>? resumeSignal]) => _inner.pause(resumeSignal);

  @override
  void resume() => _inner.resume();

  @override
  bool get isPaused => _inner.isPaused;

  @override
  Future<E> asFuture<E>([E? futureValue]) => _inner.asFuture(futureValue);
}

/// Answers for what the room list asks as it opens, so that every test that
/// shows it need not fake them.
const _startupAnswers = <String, Object?>{'unseen_missed_calls': 0};

typedef _FakeRoomRow = ({String id, int revision, String json});

/// Shared by every fake, as Rust draws revisions for the process.
int _lastRoomListRevision = 0;

/// Holds room lists as Rust does and serves them through
/// [MeteorNative.roomListRows], with the events Rust sends with them.
mixin FakeRoomLists on MeteorNative {
  void emit(String name, [Object? payload, String? accountId]);

  /// The room list of each account as Rust holds it, under `null` for the
  /// account in front when tests leave accounts out.
  final Map<String?, ({int revision, List<_FakeRoomRow> rows})> _roomLists = {};

  /// When set, the room list of the account in front is what it returns
  /// whenever the list is read.
  List<Object?> Function()? roomSource;

  /// Makes [rooms] the room list of [accountId] without an event, as it is
  /// before Rust tells of it. A room keeps its revision while it reads the
  /// same.
  void setRooms(List<Object?> rooms, [String? accountId]) {
    final before = {
      for (final row in _roomLists[accountId]?.rows ?? const <_FakeRoomRow>[])
        row.id: row,
    };
    final rows = [for (final room in rooms) _row(room, before)];
    final previous = _roomLists[accountId];
    final unchanged =
        previous != null &&
        previous.rows.length == rows.length &&
        [
          for (var index = 0; index < rows.length; index++)
            identical(previous.rows[index], rows[index]),
        ].every((same) => same);
    if (unchanged) {
      return;
    }
    final list = (revision: ++_lastRoomListRevision, rows: rows);
    _roomLists[accountId] = list;
    (_roomHistory[accountId] ??= {})[list.revision] = rows;
  }

  /// Every revision of each account's list that Rust still knows the
  /// changes since.
  final Map<String?, Map<int, List<_FakeRoomRow>>> _roomHistory = {};

  /// Has Rust forget what changed before now, as it does past its backlog.
  void forgetRoomListChanges([String? accountId]) =>
      _roomHistory.remove(accountId);

  _FakeRoomRow _row(Object? room, Map<String, _FakeRoomRow> before) {
    final id = (room! as Map<String, Object?>)['id']! as String;
    final json = jsonEncode(room);
    final known = before[id];
    return known != null && known.json == json
        ? known
        : (id: id, revision: ++_lastRoomListRevision, json: json);
  }

  /// [setRooms] along with the event Rust sends then.
  void emitRooms(
    List<Object?> rooms, {
    String? accountId,
    bool wholeList = false,
  }) {
    setRooms(rooms, accountId);
    _emitRoomListChanged(accountId, wholeList: wholeList);
  }

  /// Puts [room] in the room list of [accountId] in place of the room with
  /// its ID, or last, along with the event Rust sends then.
  void emitRoom(Object? room, [String? accountId]) {
    final id = (room! as Map<String, Object?>)['id'];
    final rows = _roomLists[accountId]?.rows ?? const <_FakeRoomRow>[];
    final rooms = <Object?>[
      for (final row in rows) row.id == id ? room : jsonDecode(row.json),
      if (!rows.any((row) => row.id == id)) room,
    ];
    emitRooms(rooms, accountId: accountId);
  }

  void _emitRoomListChanged(String? accountId, {required bool wholeList}) =>
      emit('room_list_changed', {
        'revision': _roomLists[accountId]?.revision ?? 0,
        'wholeList': wholeList,
      }, accountId);

  /// How often the room list was read.
  int roomListReads = 0;

  /// How many rows were decoded from their JSON.
  int roomRowDecodes = 0;

  /// How many rows were looked at, decoded or not.
  int roomRowReads = 0;

  /// Leaves [accountId] without a room list, as Rust has none for an
  /// account it does not know.
  /// Leaves [accountId] known but with no session, whose list Rust reads
  /// as empty and at no revision.
  void endSession([String? accountId]) {
    _roomLists[accountId] = (revision: 0, rows: const []);
    _roomHistory.remove(accountId);
  }

  void dropRooms([String? accountId]) {
    _roomLists.remove(accountId);
    _roomHistory.remove(accountId);
  }

  @override
  RoomListRows? roomListRows(String? accountId, {int since = 0}) {
    roomListReads++;
    final source = roomSource;
    if (accountId == null && source != null) {
      setRooms(source());
    }
    // Rooms set without an account are those of whichever account asks.
    final key = _roomLists.containsKey(accountId) ? accountId : null;
    final list = _roomLists[key];
    if (list == null) {
      return null;
    }
    final before = _roomHistory[key]?[since];
    return _FakeRoomListRows(
      this,
      list.revision,
      list.rows,
      before == null ? null : _changesSince(before, list.rows),
    );
  }

  /// `null` when rooms that stayed came in another order, which Rust never
  /// does as it keeps them in the order of their IDs.
  static ({List<int> changed, List<String> removed})? _changesSince(
    List<_FakeRoomRow> before,
    List<_FakeRoomRow> now,
  ) {
    final revisions = {for (final row in before) row.revision};
    final ids = {for (final row in now) row.id};
    final idsBefore = {for (final row in before) row.id};
    final stayed = [
      for (final row in before)
        if (ids.contains(row.id)) row.id,
    ];
    final stayedNow = [
      for (final row in now)
        if (idsBefore.contains(row.id)) row.id,
    ];
    if (stayed.join('\n') != stayedNow.join('\n')) {
      return null;
    }
    return (
      changed: [
        for (var index = 0; index < now.length; index++)
          if (!revisions.contains(now[index].revision)) index,
      ],
      removed: [
        for (final row in before)
          if (!ids.contains(row.id)) row.id,
      ],
    );
  }
}

class _FakeRoomListRows implements RoomListRows {
  _FakeRoomListRows(this._native, this.revision, this._rows, this._since);

  final FakeRoomLists _native;

  @override
  final int revision;
  final List<_FakeRoomRow> _rows;
  final ({List<int> changed, List<String> removed})? _since;

  @override
  int get length => _rows.length;

  @override
  bool get isWhole => _since == null;

  @override
  List<int> get changed => _since?.changed ?? const [];

  @override
  List<String> get removed => _since?.removed ?? const [];

  @override
  int revisionAt(int index) {
    _native.roomRowReads++;
    return _rows[index].revision;
  }

  @override
  Object? jsonAt(int index) {
    _native.roomRowDecodes++;
    return jsonDecode(_rows[index].json);
  }

  @override
  void release() {}
}

/// What `verification_status` answers for an account that verifies nothing,
/// which the app asks of each session it starts and of each it switches
/// away from.
const Map<String, Object?> noVerifications = {
  'ownDeviceStatus': 'verified',
  'recoveryState': 'disabled',
  'keyBackupState': 'notSetUp',
  'devices': <Object>[],
  'flows': <Object>[],
};

/// Answers for the commands every open chat room issues besides its
/// timeline: no knock requests, joined, no member profiles, nothing pinned,
/// no identity warnings, nobody typing, an unencrypted room and no link
/// previews.
final Map<String, Object?> chatRoomResponses = {
  'knock_requests': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'requests': <Object>[],
  },
  'own_membership': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'membership': 'joined',
  },
  'room_unread_mentions': <String>[],
  'room_member_profiles': {'profiles': <Object>[], 'failedUserIds': <String>[]},
  'search_index_coverage': (Map<String, Object?> args) => {
    'historyComplete': false,
    'backfilling': false,
  },
  'room_encryption': false,
  'link_preview': {'preview': null, 'freshUntil': null},
  'room_details': (Map<String, Object?> args) => {
    'id': args['roomId'],
    'name': 'Room',
    'isEncrypted': false,
    'isDirect': false,
    'joinedMembersCount': 2,
    'notificationMode': 'allMessages',
    'profilePermissions': {
      'canEditName': false,
      'canEditTopic': false,
      'canEditAvatar': false,
    },
  },
  'pinned_messages': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'canPin': false,
    'isLoading': false,
    'messages': <Object>[],
  },
  'room_identity_warnings': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'warnings': <Object>[],
  },
  'typing_users': (Map<String, Object?> args) => {
    'roomId': args['roomId'],
    'users': <Object>[],
  },
};
