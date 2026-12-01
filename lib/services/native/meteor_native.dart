/// Bound to the `hub` library that `hook/build.dart` bundles with the app.
@DefaultAsset('package:meteor/hub')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';
import 'package:meteor/services/native/generated/event_names.g.dart';

/// Low-level FFI bindings to the `hub` Rust crate (`native/hub/src/ffi`).
///
/// - [command] runs a named async command on the Rust runtime and completes
///   with the posted result; the wire format is documented in
///   `native/hub/src/ffi/runtime.rs`.
/// - [events] is the raw stream of Rust-initiated notifications.
/// - The `snapshot*` functions are synchronous, `isLeaf` queries that never
///   block and can be called from `build()`.
///
/// Typed wrappers live in `hub.dart`; UI code should not use this class
/// directly.
class MeteorNative {
  MeteorNative._() : _isStandIn = false {
    _port.listen(dispatch);
    final generation = _meteorInit(
      NativeApi.postCObject,
      _port.sendPort.nativePort,
    );
    _nextRequestId = firstRequestId(generation);
  }

  /// A stand-in for widget tests, which never call into the Rust library;
  /// subclasses override [command] and [events].
  @visibleForTesting
  MeteorNative.forTesting() : _isStandIn = true {
    _port.close();
  }

  static MeteorNative? _instance;

  /// Must be called once before any use, typically from `main()`.
  static void initialize() {
    _instance ??= MeteorNative._();
  }

  /// A stand-in is a Rust of its own: what the app keeps of a session goes
  /// with the instance it came from.
  @visibleForTesting
  static set instanceForTesting(MeteorNative? instance) {
    _instance = instance;
  }

  /// [foregroundAccountId] where this isolate runs the app, `null` where it
  /// does not, as in the push handler's.
  static String? get foregroundAccountIdIfRunning =>
      _instance?.foregroundAccountId;

  /// [instance], or `null` before [initialize].
  static MeteorNative? get instanceIfInitialized => _instance;

  static MeteorNative get instance {
    final instance = _instance;
    if (instance == null) {
      throw StateError('MeteorNative.initialize() has not been called');
    }
    return instance;
  }

  // Message tags shared with `native/hub/src/ffi/runtime.rs`.
  static const int _tagCommandResult = 0;
  static const int _tagEvent = 1;

  static const _foregroundAccountEvent = HubEventNames.foregroundAccount;

  final bool _isStandIn;

  /// Whether this is a stand-in of a test rather than the Rust library.
  bool get isStandIn => _isStandIn;
  final ReceivePort _port = ReceivePort('meteor_native');
  final Map<int, Completer<NativeCommandResult>> _pendingCommands = {};
  final StreamController<NativeEvent> _events = StreamController.broadcast();
  int _nextRequestId = 1;
  String? _foregroundAccountId;

  /// The account the user interface shows, `null` while there is none. It
  /// comes with the events rather than from a command, so that it changes
  /// exactly between the events of one account and those of the next.
  String? get foregroundAccountId => _foregroundAccountId;

  /// After a hot restart the Rust runtime still finishes commands sent by the
  /// previous isolate and posts their results to the new port. Prefixing ids
  /// with the port generation from `meteor_init` keeps those stale results
  /// from completing a new request that happens to reuse the same counter.
  @visibleForTesting
  static int firstRequestId(int portGeneration) => (portGeneration << 32) + 1;

  Pointer<Void> timelineSnapshot(
    Pointer<Uint8> account,
    int accountLength,
    Pointer<Uint8> key,
    int keyLength,
  ) => _meteorAccountTimelineSnapshot(account, accountLength, key, keyLength);

  int snapshotRevision(Pointer<Void> snapshot) =>
      _meteorSnapshotRevision(snapshot);

  int snapshotLen(Pointer<Void> snapshot) => _meteorSnapshotLen(snapshot);

  /// -1 when the snapshot has no read marker.
  int snapshotReadMarkerIndex(Pointer<Void> snapshot) =>
      _meteorSnapshotReadMarkerIndex(snapshot);

  int snapshotItemRevision(Pointer<Void> snapshot, int index) =>
      _meteorSnapshotItemRevision(snapshot, index);

  MeteorSlice snapshotItemBytes(Pointer<Void> snapshot, int index) =>
      _meteorSnapshotItemBytes(snapshot, index);

  void snapshotRelease(Pointer<Void> snapshot) =>
      _meteorSnapshotRelease(snapshot);

  /// The rows of [accountId]'s room list as Rust holds them now, empty while
  /// the account has no session, or `null` for an account Rust does not
  /// know. [since] is the list revision read last, 0 for none: the result
  /// tells which rows changed since. The caller must [RoomListRows.release]
  /// the result.
  RoomListRows? roomListRows(String? accountId, {int since = 0}) {
    if (accountId == null) {
      return null;
    }
    final account = NativeUtf8(accountId);
    try {
      final snapshot = _meteorRoomListSnapshot(
        account.pointer,
        account.length,
        since,
      );
      return snapshot == nullptr ? null : _NativeRoomListRows(snapshot);
    } finally {
      account.dispose();
    }
  }

  /// All Rust-initiated events; filter by [NativeEvent.name] at the call site.
  Stream<NativeEvent> get events => _events.stream;

  /// As [command], along with the id to reach it by while it runs.
  (Future<NativeCommandResult>, int) reachableCommand(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) {
    final requestId = _nextRequestId;
    final answer = command(name, args, payload, accountId);
    return (answer, requestId);
  }

  /// Ends a command: it then answers with a failure. Ending it after its
  /// answer does nothing. Stand-ins answer on their own, so there is nothing
  /// to end.
  void cancelCommand(int requestId) {
    if (!_isStandIn) {
      _meteorCancelCommand(requestId);
    }
  }

  /// Asks a command waiting to try again for its next attempt now.
  void retryCommand(int requestId) {
    if (!_isStandIn) {
      _meteorRetryCommand(requestId);
    }
  }

  /// Sends [name] with camelCase JSON [args] and an optional raw [payload],
  /// for [accountId] or for no account at all. Completes with the Rust
  /// result; never throws for command failures.
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) {
    final requestId = _nextRequestId++;
    final completer = Completer<NativeCommandResult>();
    _pendingCommands[requestId] = completer;

    final accountBytes = utf8.encode(accountId ?? '');
    final nameBytes = utf8.encode(name);
    final argsBytes = utf8.encode(args.isEmpty ? '' : jsonEncode(args));
    final payloadLength = payload?.length ?? 0;
    final totalLength =
        accountBytes.length +
        nameBytes.length +
        argsBytes.length +
        payloadLength;
    final buffer = malloc.allocate<Uint8>(totalLength);
    try {
      final view = buffer.asTypedList(totalLength);
      view.setAll(0, accountBytes);
      final namePointer = buffer + accountBytes.length;
      final argsPointer = namePointer + nameBytes.length;
      final payloadPointer = argsPointer + argsBytes.length;
      view.setAll(accountBytes.length, nameBytes);
      view.setAll(accountBytes.length + nameBytes.length, argsBytes);
      if (payload != null) {
        view.setAll(
          accountBytes.length + nameBytes.length + argsBytes.length,
          payload,
        );
      }
      _meteorAccountCommand(
        buffer,
        accountBytes.length,
        namePointer,
        nameBytes.length,
        argsPointer,
        argsBytes.length,
        payloadPointer,
        payloadLength,
        requestId,
      );
    } finally {
      // Rust copies every argument before `meteor_account_command` returns.
      malloc.free(buffer);
    }
    return completer.future;
  }

  /// Takes in one message of the wire format of
  /// `native/hub/src/ffi/runtime.rs`.
  @visibleForTesting
  void dispatch(dynamic raw) {
    final fields = raw as List<Object?>;
    switch (fields[0] as int) {
      case _tagCommandResult:
        final completer = _pendingCommands.remove(fields[1] as int);
        completer?.complete(
          NativeCommandResult(
            ok: fields[2] as bool,
            error: fields[3] as String?,
            json: fields[4] as String?,
            bytes: fields[5] as Uint8List?,
            errorCode: fields.length > 6 ? fields[6] as String? : null,
          ),
        );
      case _tagEvent:
        final name = fields[1] as String;
        final accountId = fields.length > 3 ? fields[3] as String? : null;
        final event = fields[2] as String;
        if (name == _foregroundAccountEvent) {
          _foregroundAccountId = jsonDecode(event) as String?;
        }
        _events.add(
          NativeEvent.encoded(
            name: name,
            json: event,
            accountId: accountId,
            isInForeground:
                accountId == null || accountId == _foregroundAccountId,
          ),
        );
    }
  }
}

@Native<Void Function(Uint64)>(symbol: 'meteor_cancel_command', isLeaf: true)
external void _meteorCancelCommand(int requestId);

@Native<Void Function(Uint64)>(symbol: 'meteor_retry_command', isLeaf: true)
external void _meteorRetryCommand(int requestId);

@Native<
  Uint32 Function(
    Pointer<NativeFunction<Int8 Function(Int64, Pointer<Dart_CObject>)>>,
    Int64,
  )
>(symbol: 'meteor_init')
external int _meteorInit(
  Pointer<NativeFunction<Int8 Function(Int64, Pointer<Dart_CObject>)>> post,
  int port,
);

@Native<
  Void Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Uint64,
  )
>(symbol: 'meteor_account_command', isLeaf: true)
external void _meteorAccountCommand(
  Pointer<Uint8> account,
  int accountLength,
  Pointer<Uint8> name,
  int nameLength,
  Pointer<Uint8> args,
  int argsLength,
  Pointer<Uint8> payload,
  int payloadLength,
  int requestId,
);

@Native<Pointer<Void> Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size)>(
  symbol: 'meteor_account_timeline_snapshot',
  isLeaf: true,
)
external Pointer<Void> _meteorAccountTimelineSnapshot(
  Pointer<Uint8> account,
  int accountLength,
  Pointer<Uint8> key,
  int keyLength,
);

@Native<Uint64 Function(Pointer<Void>)>(
  symbol: 'meteor_snapshot_revision',
  isLeaf: true,
)
external int _meteorSnapshotRevision(Pointer<Void> snapshot);

@Native<Uint32 Function(Pointer<Void>)>(
  symbol: 'meteor_snapshot_len',
  isLeaf: true,
)
external int _meteorSnapshotLen(Pointer<Void> snapshot);

@Native<Int64 Function(Pointer<Void>)>(
  symbol: 'meteor_snapshot_read_marker_index',
  isLeaf: true,
)
external int _meteorSnapshotReadMarkerIndex(Pointer<Void> snapshot);

@Native<Uint64 Function(Pointer<Void>, Uint32)>(
  symbol: 'meteor_snapshot_item_revision',
  isLeaf: true,
)
external int _meteorSnapshotItemRevision(Pointer<Void> snapshot, int index);

@Native<MeteorSlice Function(Pointer<Void>, Uint32)>(
  symbol: 'meteor_snapshot_item_bytes',
  isLeaf: true,
)
external MeteorSlice _meteorSnapshotItemBytes(
  Pointer<Void> snapshot,
  int index,
);

@Native<Void Function(Pointer<Void>)>(
  symbol: 'meteor_snapshot_release',
  isLeaf: true,
)
external void _meteorSnapshotRelease(Pointer<Void> snapshot);

@Native<Pointer<Void> Function(Pointer<Uint8>, Size, Uint64)>(
  symbol: 'meteor_room_list_snapshot',
  isLeaf: true,
)
external Pointer<Void> _meteorRoomListSnapshot(
  Pointer<Uint8> account,
  int accountLength,
  int since,
);

@Native<Bool Function(Pointer<Void>)>(
  symbol: 'meteor_room_list_snapshot_is_whole',
  isLeaf: true,
)
external bool _meteorRoomListSnapshotIsWhole(Pointer<Void> snapshot);

@Native<Uint32 Function(Pointer<Void>)>(
  symbol: 'meteor_room_list_snapshot_changed_len',
  isLeaf: true,
)
external int _meteorRoomListSnapshotChangedLen(Pointer<Void> snapshot);

@Native<Uint32 Function(Pointer<Void>, Uint32)>(
  symbol: 'meteor_room_list_snapshot_changed_index',
  isLeaf: true,
)
external int _meteorRoomListSnapshotChangedIndex(
  Pointer<Void> snapshot,
  int nth,
);

@Native<Uint32 Function(Pointer<Void>)>(
  symbol: 'meteor_room_list_snapshot_removed_len',
  isLeaf: true,
)
external int _meteorRoomListSnapshotRemovedLen(Pointer<Void> snapshot);

@Native<MeteorSlice Function(Pointer<Void>, Uint32)>(
  symbol: 'meteor_room_list_snapshot_removed_id',
  isLeaf: true,
)
external MeteorSlice _meteorRoomListSnapshotRemovedId(
  Pointer<Void> snapshot,
  int nth,
);

@Native<Uint64 Function(Pointer<Void>)>(
  symbol: 'meteor_room_list_snapshot_revision',
  isLeaf: true,
)
external int _meteorRoomListSnapshotRevision(Pointer<Void> snapshot);

@Native<Uint32 Function(Pointer<Void>)>(
  symbol: 'meteor_room_list_snapshot_len',
  isLeaf: true,
)
external int _meteorRoomListSnapshotLen(Pointer<Void> snapshot);

@Native<Uint64 Function(Pointer<Void>, Uint32)>(
  symbol: 'meteor_room_list_snapshot_row_revision',
  isLeaf: true,
)
external int _meteorRoomListSnapshotRowRevision(
  Pointer<Void> snapshot,
  int index,
);

@Native<MeteorSlice Function(Pointer<Void>, Uint32)>(
  symbol: 'meteor_room_list_snapshot_row_bytes',
  isLeaf: true,
)
external MeteorSlice _meteorRoomListSnapshotRowBytes(
  Pointer<Void> snapshot,
  int index,
);

@Native<Void Function(Pointer<Void>)>(
  symbol: 'meteor_room_list_snapshot_release',
  isLeaf: true,
)
external void _meteorRoomListSnapshotRelease(Pointer<Void> snapshot);

/// `MeteorSlice` from `native/hub/src/ffi/mod.rs`: a borrowed byte range.
final class MeteorSlice extends Struct {
  external Pointer<Uint8> ptr;

  @Uint32()
  external int len;
}

/// Raw outcome of a command; [json] is the still-encoded JSON payload.
class NativeCommandResult {
  final bool ok;
  final String? error;

  /// Wire name of the Rust `ErrorCode`, see [HubErrorCode].
  final String? errorCode;
  final String? json;
  final Uint8List? bytes;

  const NativeCommandResult({
    required this.ok,
    required this.error,
    required this.json,
    required this.bytes,
    this.errorCode,
  });

  /// Decoded JSON payload, or `null` when the command produced none.
  Object? get value => json == null ? null : jsonDecode(json!);
}

/// One revision of an account's room list, in the order of the room IDs,
/// with what changed since the revision the reader asked from. Reading it
/// never blocks.
abstract interface class RoomListRows {
  int get revision;

  int get length;

  /// Whether the reader is to take every row: it held no revision of this
  /// list, or one older than the changes Rust keeps.
  bool get isWhole;

  /// The indices of the rows that changed since, when not [isWhole].
  List<int> get changed;

  /// The IDs of the rooms that left the list since, when not [isWhole].
  List<String> get removed;

  /// The revision of the row, which no other row has, of any room or
  /// account: a row at a revision read before reads the same.
  int revisionAt(int index);

  /// The row's `RoomSummaryData`, decoded from JSON.
  Object? jsonAt(int index);

  void release();
}

final class _NativeRoomListRows implements RoomListRows {
  _NativeRoomListRows(this._snapshot);

  static final _jsonUtf8 = const Utf8Decoder().fuse(const JsonDecoder());

  final Pointer<Void> _snapshot;

  @override
  int get revision => _meteorRoomListSnapshotRevision(_snapshot);

  @override
  int get length => _meteorRoomListSnapshotLen(_snapshot);

  @override
  bool get isWhole => _meteorRoomListSnapshotIsWhole(_snapshot);

  @override
  List<int> get changed => [
    for (var nth = 0; nth < _meteorRoomListSnapshotChangedLen(_snapshot); nth++)
      _meteorRoomListSnapshotChangedIndex(_snapshot, nth),
  ];

  @override
  List<String> get removed => [
    for (var nth = 0; nth < _meteorRoomListSnapshotRemovedLen(_snapshot); nth++)
      _decodeSlice(_meteorRoomListSnapshotRemovedId(_snapshot, nth)),
  ];

  static String _decodeSlice(MeteorSlice slice) =>
      utf8.decode(slice.ptr.asTypedList(slice.len));

  @override
  int revisionAt(int index) =>
      _meteorRoomListSnapshotRowRevision(_snapshot, index);

  @override
  Object? jsonAt(int index) {
    final slice = _meteorRoomListSnapshotRowBytes(_snapshot, index);
    // The view borrows snapshot memory; decoding copies everything out.
    return _jsonUtf8.convert(slice.ptr.asTypedList(slice.len));
  }

  @override
  void release() => _meteorRoomListSnapshotRelease(_snapshot);
}

class NativeEvent {
  final String name;

  /// Decoded when first asked for: nobody asks for most of what an account
  /// in the background says, and its room list is the largest event there is.
  late final Object? payload = _decodePayload();
  final Object? Function() _decodePayload;

  /// The account it belongs to, `null` for an event of the app as a whole.
  final String? accountId;

  /// Whether it belongs to what the user interface showed when it arrived.
  /// Decided on arrival, as listeners get it later, when the account in front
  /// may have changed already.
  final bool isInForeground;

  NativeEvent({
    required this.name,
    required Object? payload,
    this.accountId,
    this.isInForeground = true,
  }) : _decodePayload = (() => payload);

  NativeEvent.encoded({
    required this.name,
    required String json,
    this.accountId,
    this.isInForeground = true,
  }) : _decodePayload = (() => jsonDecode(json));
}

/// A UTF-8 string kept in native memory so hot-path FFI calls do not
/// re-encode it. Owners must call [dispose].
class NativeUtf8 {
  NativeUtf8(String value) {
    final bytes = utf8.encode(value);
    length = bytes.length;
    pointer = malloc.allocate<Uint8>(length == 0 ? 1 : length);
    pointer.asTypedList(length).setAll(0, bytes);
  }

  late final Pointer<Uint8> pointer;
  late final int length;

  void dispose() {
    malloc.free(pointer);
  }
}
