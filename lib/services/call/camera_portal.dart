// Camera access in a Flatpak sandbox through the xdg Camera portal, by the
// patched libwebrtc the Linux app bundles (tool/libwebrtc).
//
// WebRTC lists the cameras of the sandbox only once the user allowed them,
// and asking can take as long as the user does, so a call asks when the
// camera is turned on, outside of anything else it waits for.
import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

/// What the user said about the cameras.
enum CameraAccess {
  /// WebRTC lists the cameras from now on.
  allowed,

  /// The user did not allow them, now or before.
  denied,

  /// The portal or PipeWire failed.
  failed,
}

/// One request for the cameras.
abstract interface class CameraRequest {
  /// Completes with the answer, unless [cancel] came first.
  Future<CameraAccess> get answered;

  /// Gives up the request, whose answer then goes unheard. A dialog that
  /// still asks the user stays: closing it would make the portal store a
  /// denial for good. A request made before the user answers it gets that
  /// answer.
  void cancel();
}

/// Asks for the cameras, where they go through the portal.
abstract interface class CameraPortal {
  /// A request for the cameras, or `null` where WebRTC reads them without
  /// asking, as outside a sandbox.
  CameraRequest? ask();

  /// Each time a camera comes or goes after the user allowed them, which
  /// WebRTC does not tell of by itself on Linux.
  Stream<void> get changes;

  /// Completes when the question the user is being asked is off the screen,
  /// also for a request that was cancelled; `null` while the user is not
  /// being asked.
  Future<void>? get questionAnswered;
}

/// What the library does, for [NativeCameraPortal].
abstract interface class CameraLibrary {
  /// Asks for the cameras, with the answer going to [port] as
  /// `request * 8 + answer`, and returns the request's number, or 0 where
  /// cameras do not go through the portal.
  int ask(SendPort port);

  /// Gives up a request; nothing comes for it after.
  void cancel(int request);

  /// Has a message sent to [port] whenever the allowed cameras changed, in
  /// place of the port of an earlier call.
  void watch(SendPort port);

  /// Whether the user is being asked; if so, calls [answered] once the
  /// question is off the screen.
  bool whenAnswered(void Function() answered);
}

/// The portal through [CameraLibrary].
class NativeCameraPortal implements CameraPortal {
  NativeCameraPortal(this._library);

  /// The portal of the library linked into the app, or `null` where there is
  /// none, as in tests and on platforms other than Linux.
  static final NativeCameraPortal? native = switch (_LinkedLibrary.load()) {
    final library? => NativeCameraPortal(library),
    null => null,
  };

  final CameraLibrary _library;
  RawReceivePort? _watching;
  late final StreamController<void> _changes = StreamController.broadcast(
    onListen: () {
      final port = RawReceivePort((_) => _changes.add(null), 'CameraChanges');
      _watching = port;
      _library.watch(port.sendPort);
    },
    // The library keeps sending to the port, which drops it once closed.
    onCancel: () => _watching?.close(),
  );

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<void>? get questionAnswered {
    final answered = Completer<void>();
    return _library.whenAnswered(answered.complete) ? answered.future : null;
  }

  @override
  CameraRequest? ask() {
    final request = _NativeRequest(_library);
    final id = _library.ask(request._port.sendPort);
    if (id == 0) {
      request._port.close();
      return null;
    }
    request._id = id;
    return request;
  }
}

class _NativeRequest implements CameraRequest {
  _NativeRequest(this._library) {
    _port = RawReceivePort(_receive, 'CameraRequest');
  }

  final CameraLibrary _library;
  late final RawReceivePort _port;
  int _id = 0;
  final _answered = Completer<CameraAccess>();
  var _done = false;

  static const _allowed = 1;
  static const _denied = 2;

  @override
  Future<CameraAccess> get answered => _answered.future;

  void _receive(Object? message) {
    if (_done || message is! int || message ~/ 8 != _id) return;
    _done = true;
    _port.close();
    _answered.complete(switch (message % 8) {
      _allowed => CameraAccess.allowed,
      _denied => CameraAccess.denied,
      _ => CameraAccess.failed,
    });
  }

  @override
  void cancel() {
    if (_done) return;
    _done = true;
    _port.close();
    _library.cancel(_id);
  }
}

typedef _AskNative = Int64 Function(Pointer<Void>, Int64);
typedef _Ask = int Function(Pointer<Void>, int);
typedef _WatchNative = Void Function(Pointer<Void>, Int64);
typedef _Watch = void Function(Pointer<Void>, int);
typedef _AnsweredNative = Void Function(Pointer<Void>);
typedef _WhenAnsweredNative = Int32 Function(
  Pointer<NativeFunction<_AnsweredNative>>,
  Pointer<Void>,
);
typedef _WhenAnswered = int Function(
  Pointer<NativeFunction<_AnsweredNative>>,
  Pointer<Void>,
);

class _LinkedLibrary implements CameraLibrary {
  _LinkedLibrary(this._ask, this._cancel, this._watch, this._whenAnswered);

  final _Ask _ask;
  final void Function(int request) _cancel;
  final _Watch _watch;
  final _WhenAnswered _whenAnswered;

  static _LinkedLibrary? load() {
    final process = DynamicLibrary.process();
    if (!process.providesSymbol('meteor_camera_access')) return null;
    final library = _LinkedLibrary(
      process.lookupFunction<_AskNative, _Ask>('meteor_camera_access'),
      process.lookupFunction<Void Function(Int64), void Function(int)>(
        'meteor_camera_cancel',
      ),
      process.lookupFunction<_WatchNative, _Watch>('meteor_camera_watch'),
      process.lookupFunction<_WhenAnsweredNative, _WhenAnswered>(
        'meteor_camera_when_answered',
      ),
    );
    // Requests made before a hot restart have nobody waiting for them.
    process.lookupFunction<Void Function(), void Function()>(
      'meteor_camera_forget',
    )();
    return library;
  }

  @override
  int ask(SendPort port) => _ask(NativeApi.postCObject.cast(), port.nativePort);

  @override
  void cancel(int request) => _cancel(request);

  @override
  void watch(SendPort port) =>
      _watch(NativeApi.postCObject.cast(), port.nativePort);

  @override
  bool whenAnswered(void Function() answered) {
    // The library calls from a thread of its own.
    late final NativeCallable<_AnsweredNative> callable;
    callable = NativeCallable<_AnsweredNative>.listener((Pointer<Void> _) {
      callable.close();
      answered();
    });
    final asked = _whenAnswered(callable.nativeFunction, nullptr) != 0;
    if (!asked) callable.close();
    return asked;
  }
}
