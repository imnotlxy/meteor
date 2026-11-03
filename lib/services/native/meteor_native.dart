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
  MeteorNative._() {
    _port.listen(_dispatch);
    final generation = _meteorInit(
      NativeApi.postCObject,
      _port.sendPort.nativePort,
    );
    _nextRequestId = firstRequestId(generation);
  }

  /// A stand-in for widget tests, which never call into the Rust library;
  /// subclasses override [command] and [events].
  @visibleForTesting
  MeteorNative.forTesting() {
    _port.close();
  }

  static MeteorNative? _instance;

  /// Must be called once before any use, typically from `main()`.
  static void initialize() {
    _instance ??= MeteorNative._();
  }

  @visibleForTesting
  static set instanceForTesting(MeteorNative? instance) {
    _instance = instance;
  }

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

  final ReceivePort _port = ReceivePort('meteor_native');
  final Map<int, Completer<NativeCommandResult>> _pendingCommands = {};
  final StreamController<NativeEvent> _events = StreamController.broadcast();
  int _nextRequestId = 1;

  /// After a hot restart the Rust runtime still finishes commands sent by the
  /// previous isolate and posts their results to the new port. Prefixing ids
  /// with the port generation from `meteor_init` keeps those stale results
  /// from completing a new request that happens to reuse the same counter.
  @visibleForTesting
  static int firstRequestId(int portGeneration) => (portGeneration << 32) + 1;

  Pointer<Void> timelineSnapshot(Pointer<Uint8> key, int keyLength) =>
      _meteorTimelineSnapshot(key, keyLength);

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

  /// All Rust-initiated events; filter by [NativeEvent.name] at the call site.
  Stream<NativeEvent> get events => _events.stream;

  /// Sends [name] with camelCase JSON [args] and an optional raw [payload].
  /// Completes with the Rust result; never throws for command failures.
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) {
    final requestId = _nextRequestId++;
    final completer = Completer<NativeCommandResult>();
    _pendingCommands[requestId] = completer;

    final nameBytes = utf8.encode(name);
    final argsBytes = utf8.encode(args.isEmpty ? '' : jsonEncode(args));
    final payloadLength = payload?.length ?? 0;
    final totalLength = nameBytes.length + argsBytes.length + payloadLength;
    final buffer = malloc.allocate<Uint8>(totalLength);
    try {
      final view = buffer.asTypedList(totalLength);
      view.setAll(0, nameBytes);
      view.setAll(nameBytes.length, argsBytes);
      if (payload != null) {
        view.setAll(nameBytes.length + argsBytes.length, payload);
      }
      final argsPointer = buffer + nameBytes.length;
      final payloadPointer = argsPointer + argsBytes.length;
      _meteorCommand(
        buffer,
        nameBytes.length,
        argsPointer,
        argsBytes.length,
        payloadPointer,
        payloadLength,
        requestId,
      );
    } finally {
      // Rust copies every argument before `meteor_command` returns.
      malloc.free(buffer);
    }
    return completer.future;
  }

  void _dispatch(dynamic raw) {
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
        _events.add(
          NativeEvent(
            name: fields[1] as String,
            payload: jsonDecode(fields[2] as String),
          ),
        );
    }
  }
}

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
    Uint64,
  )
>(symbol: 'meteor_command', isLeaf: true)
external void _meteorCommand(
  Pointer<Uint8> name,
  int nameLength,
  Pointer<Uint8> args,
  int argsLength,
  Pointer<Uint8> payload,
  int payloadLength,
  int requestId,
);

@Native<Pointer<Void> Function(Pointer<Uint8>, Size)>(
  symbol: 'meteor_timeline_snapshot',
  isLeaf: true,
)
external Pointer<Void> _meteorTimelineSnapshot(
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

class NativeEvent {
  final String name;
  final Object? payload;

  const NativeEvent({required this.name, required this.payload});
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
