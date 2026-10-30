import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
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
  MeteorNative._(this._library) {
    _port.listen(_dispatch);
    final generation = _init(NativeApi.postCObject, _port.sendPort.nativePort);
    _nextRequestId = firstRequestId(generation);
  }

  /// A stand-in for widget tests, which run without the Rust library;
  /// subclasses override [command] and [events].
  @visibleForTesting
  MeteorNative.forTesting() : _library = DynamicLibrary.process() {
    _port.close();
  }

  static MeteorNative? _instance;

  /// Must be called once before any use, typically from `main()`.
  static void initialize() {
    _instance ??= MeteorNative._(_openLibrary());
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

  /// Opens the hub library without registering a Dart port. Used by
  /// [initialize] and by isolates that only need the blocking entry points
  /// (e.g. the Android background push handler).
  static DynamicLibrary openLibrary() => _openLibrary();

  static DynamicLibrary _openLibrary() {
    if (Platform.isLinux || Platform.isAndroid) {
      return DynamicLibrary.open('libhub.so');
    }
    if (Platform.isWindows) {
      return DynamicLibrary.open('hub.dll');
    }
    if (Platform.isIOS || Platform.isMacOS) {
      // Hub is statically linked into the process (SPM has no rust_builder.framework).
      final process = DynamicLibrary.process();
      if (process.providesSymbol('meteor_init')) {
        return process;
      }
      final executable = DynamicLibrary.executable();
      if (executable.providesSymbol('meteor_init')) {
        return executable;
      }
      throw StateError(
        'meteor_init is not linked into the process. '
        'libhub.a must be force-loaded and its FFI symbols exported.',
      );
    }
    throw UnsupportedError('Unsupported platform for MeteorNative');
  }

  // Message tags shared with `native/hub/src/ffi/runtime.rs`.
  static const int _tagCommandResult = 0;
  static const int _tagEvent = 1;

  final DynamicLibrary _library;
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

  late final _init = _library
      .lookupFunction<
        Uint32 Function(
          Pointer<NativeFunction<Int8 Function(Int64, Pointer<Dart_CObject>)>>,
          Int64,
        ),
        int Function(
          Pointer<NativeFunction<Int8 Function(Int64, Pointer<Dart_CObject>)>>,
          int,
        )
      >('meteor_init');

  late final _command = _library
      .lookupFunction<
        Void Function(
          Pointer<Uint8>,
          Size,
          Pointer<Uint8>,
          Size,
          Pointer<Uint8>,
          Size,
          Uint64,
        ),
        void Function(
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
          int,
        )
      >('meteor_command', isLeaf: true);

  late final timelineSnapshot = _library
      .lookupFunction<
        Pointer<Void> Function(Pointer<Uint8>, Size),
        Pointer<Void> Function(Pointer<Uint8>, int)
      >('meteor_timeline_snapshot', isLeaf: true);

  late final snapshotRevision = _library
      .lookupFunction<
        Uint64 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('meteor_snapshot_revision', isLeaf: true);

  late final snapshotLen = _library
      .lookupFunction<
        Uint32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('meteor_snapshot_len', isLeaf: true);

  late final snapshotItemRevision = _library
      .lookupFunction<
        Uint64 Function(Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int)
      >('meteor_snapshot_item_revision', isLeaf: true);

  late final snapshotItemBytes = _library
      .lookupFunction<
        MeteorSlice Function(Pointer<Void>, Uint32),
        MeteorSlice Function(Pointer<Void>, int)
      >('meteor_snapshot_item_bytes', isLeaf: true);

  late final snapshotRelease = _library
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('meteor_snapshot_release', isLeaf: true);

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
      _command(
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
