// Screen sharing through the xdg ScreenCast portal, by the patched libwebrtc
// the Linux app bundles (tool/libwebrtc).
//
// The app opens a share and waits for the user to pick what to share; once
// they did, WebRTC captures it under the share's source id, and the capture
// ends the share when it stops. Closing a share at any point, also while
// the portal still asks, closes its portal session and stream.
import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

/// What became of a share the user was asked for.
enum ScreenCastPick {
  /// The user picked what to share; [ScreenCastShare.sourceId] captures it.
  ready,

  /// The user said no, or the app closed the share first.
  cancelled,

  /// The system does not let the app record the screen.
  denied,

  /// The portal or PipeWire failed.
  failed,
}

/// How a share that was ready came to its end.
enum ScreenCastEnd {
  /// Nothing went wrong: the app closed it, the user stopped sharing, or
  /// what was shared is not there any more.
  ended,

  /// The system does not let the app record the screen any more.
  denied,

  failed,
}

/// The system does not let the app record the screen, which only the user
/// can change, in the system's settings.
class ScreenShareDenied implements Exception {
  const ScreenShareDenied();

  @override
  String toString() => 'ScreenShareDenied';
}

/// The portal or PipeWire failed to share the screen.
class ScreenCastFailed implements Exception {
  const ScreenCastFailed();

  @override
  String toString() => 'ScreenCastFailed';
}

/// One share, from asking the user until it ends.
abstract interface class ScreenCastShare {
  /// What WebRTC lists the share under once it is [ScreenCastPick.ready].
  String get sourceId;

  /// What the user picked, once they did.
  Future<ScreenCastPick> get picked;

  /// Completes when the share ends after it was ready, by the system, the
  /// user or [close], and when it ends without becoming ready, which
  /// [picked] tells more of.
  Future<ScreenCastEnd> get ended;

  /// Closes the share, whatever it is at. The capture of a ready share
  /// closes it as well when it stops.
  void close();
}

/// Opens shares, where screens are shared through the portal.
abstract interface class ScreenCastPortal {
  /// A share the user is asked for, or `null` where screens are not shared
  /// through the portal, as outside a Wayland session.
  ScreenCastShare? open({bool showCursor = true});
}

/// What the library does, for [NativeScreenCastPortal].
abstract interface class ScreenCastLibrary {
  /// Opens a share whose outcomes go to [port], as `share * 8 + outcome`,
  /// and returns its number, or 0 where screens are not shared through the
  /// portal.
  int open(SendPort port, {required bool showCursor});

  /// Closes a share, whatever it is at; nothing comes for it after.
  void close(int share);
}

/// The portal through [ScreenCastLibrary].
class NativeScreenCastPortal implements ScreenCastPortal {
  NativeScreenCastPortal(this._library);

  /// The portal of the library linked into the app, or `null` where there is
  /// none, as in tests and on platforms other than Linux.
  static final NativeScreenCastPortal? native = switch (_LinkedLibrary.load()) {
    final library? => NativeScreenCastPortal(library),
    null => null,
  };

  final ScreenCastLibrary _library;

  @override
  ScreenCastShare? open({bool showCursor = true}) {
    final share = _NativeShare(_library);
    final id = _library.open(share._port.sendPort, showCursor: showCursor);
    if (id == 0) {
      share._port.close();
      return null;
    }
    share._id = id;
    return share;
  }
}

class _NativeShare implements ScreenCastShare {
  _NativeShare(this._library) {
    _port = RawReceivePort(_receive, 'ScreenCastShare');
  }

  final ScreenCastLibrary _library;
  late final RawReceivePort _port;
  int _id = 0;
  final _picked = Completer<ScreenCastPick>();
  final _ended = Completer<ScreenCastEnd>();

  static const _ready = 1;
  static const _cancelled = 2;
  static const _failed = 3;
  static const _endedAfterReady = 4;

  @override
  String get sourceId => 'meteor-screencast-$_id';

  @override
  Future<ScreenCastPick> get picked => _picked.future;

  @override
  Future<ScreenCastEnd> get ended => _ended.future;

  void _receive(Object? message) {
    if (message is! int || message ~/ 8 != _id) return;
    switch (message % 8) {
      case _ready:
        _pick(ScreenCastPick.ready);
      case _cancelled:
        _finish(ScreenCastPick.cancelled);
      case _endedAfterReady:
        // Only a share that was ready can end; one that was not has no
        // source to capture.
        _finish(
          _picked.isCompleted ? ScreenCastPick.ready : ScreenCastPick.failed,
        );
      case _failed:
      default:
        _finish(ScreenCastPick.failed);
    }
  }

  @override
  void close() {
    if (_ended.isCompleted) return;
    _library.close(_id);
    _finish(ScreenCastPick.cancelled);
  }

  void _pick(ScreenCastPick pick) {
    if (!_picked.isCompleted) _picked.complete(pick);
  }

  /// Nothing more comes for a share that ended, or never became ready.
  void _finish(ScreenCastPick pick) {
    _pick(pick);
    // The portal does not say why it closed a session.
    if (!_ended.isCompleted) _ended.complete(ScreenCastEnd.ended);
    _port.close();
  }
}

typedef _OpenNative = Int64 Function(Pointer<Void>, Int64, Int32);
typedef _Open = int Function(Pointer<Void>, int, int);

class _LinkedLibrary implements ScreenCastLibrary {
  _LinkedLibrary(this._open, this._close);

  final _Open _open;
  final void Function(int share) _close;

  static _LinkedLibrary? load() {
    final process = DynamicLibrary.process();
    if (!process.providesSymbol('meteor_screencast_open')) return null;
    final library = _LinkedLibrary(
      process.lookupFunction<_OpenNative, _Open>('meteor_screencast_open'),
      process.lookupFunction<Void Function(Int64), void Function(int)>(
        'meteor_screencast_close',
      ),
    );
    // Shares opened before a hot restart have nobody waiting for them.
    process.lookupFunction<Void Function(), void Function()>(
      'meteor_screencast_forget',
    )();
    return library;
  }

  @override
  int open(SendPort port, {required bool showCursor}) =>
      _open(NativeApi.postCObject.cast(), port.nativePort, showCursor ? 1 : 0);

  @override
  void close(int share) => _close(share);
}
