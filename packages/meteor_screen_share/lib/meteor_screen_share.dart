/// Shares a screen or window the user picks at the system's own picker,
/// which only macOS has: the picker is the user's consent, so the app asks
/// for no screen recording permission first.
///
/// What is captured goes to flutter_webrtc's plugin as a local video track,
/// which Dart then wraps like one `getDisplayMedia` returned.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show MediaStream;
// The stream is one flutter_webrtc's plugin holds without having answered a
// call with it, so there is no public way to get its Dart side.
// ignore: implementation_imports
import 'package:flutter_webrtc/src/native/media_stream_impl.dart'
    show MediaStreamNative;
import 'package:meteor_plugin_support/meteor_plugin_support.dart';

/// What became of a share the user was asked for.
enum SystemScreenPick {
  /// The user picked what to share; [SystemScreenShare.capture] captures it.
  ready,

  /// The user picked nothing, or the app closed the share first.
  cancelled,

  /// The system does not let the app record the screen.
  denied,

  failed,
}

/// How a share that was ready came to its end.
enum SystemScreenEnd {
  /// Nothing went wrong: the app closed it, the user stopped sharing, or
  /// what was shared is not there any more.
  ended,

  /// The system does not let the app record the screen any more.
  denied,

  failed,
}

/// Why a picked screen or window could not be captured.
enum SystemScreenCaptureError {
  /// The system does not let the app record the screen.
  denied,

  /// The share was closed, or the system ended it, before it was captured.
  ended,

  failed,
}

typedef SystemScreenCaptureException =
    PlatformCallException<SystemScreenCaptureError>;

/// What is captured of a share: a local stream of flutter_webrtc with one
/// video track, like one `getDisplayMedia` returned.
@immutable
class SystemScreenCapture {
  const SystemScreenCapture({
    required this.stream,
    required this.width,
    required this.height,
  });

  final MediaStream stream;

  /// The size of the frames in pixels, as long as what is shared keeps its
  /// size.
  final int width;
  final int height;
}

/// One share, from asking the user until it ends.
class SystemScreenShare {
  SystemScreenShare._(this.id);

  final int id;
  final _picked = Completer<SystemScreenPick>();
  final _ended = Completer<SystemScreenEnd>();

  /// What the user picked, once they did.
  Future<SystemScreenPick> get picked => _picked.future;

  /// Completes when the share ends after it was ready, by the system, the
  /// user or [close], and when it ends without becoming ready, which
  /// [picked] tells more of.
  Future<SystemScreenEnd> get ended => _ended.future;

  /// Starts capturing what the user picked, once it is
  /// [SystemScreenPick.ready]. The track stops capturing when flutter_webrtc
  /// disposes of it, and when the share ends.
  ///
  /// Throws [SystemScreenCaptureException].
  Future<SystemScreenCapture> capture() async {
    final track = await withPlatformErrors(
      () => MeteorScreenShare._channel.invokeMapMethod<String, Object?>(
        'capture',
        {'share': id},
      ),
      (code) => switch (code) {
        'denied' => SystemScreenCaptureError.denied,
        'ended' => SystemScreenCaptureError.ended,
        _ => SystemScreenCaptureError.failed,
      },
    );
    final trackId = track!['trackId']! as String;
    return SystemScreenCapture(
      stream: MediaStreamNative(track['streamId']! as String, 'local')
        ..setMediaTracks(const [], [
          {'id': trackId, 'label': trackId, 'kind': 'video', 'enabled': true},
        ]),
      width: track['width']! as int,
      height: track['height']! as int,
    );
  }

  /// Closes the share, whatever it is at: the system stops asking or
  /// capturing for it.
  void close() {
    if (_ended.isCompleted) return;
    _finish(SystemScreenPick.cancelled);
    unawaited(MeteorScreenShare._tell('close', {'share': id}));
  }

  void _pick(SystemScreenPick pick) {
    if (!_picked.isCompleted) _picked.complete(pick);
  }

  /// Nothing more comes for a share that ended, or never became ready.
  void _finish(
    SystemScreenPick pick, [
    SystemScreenEnd end = SystemScreenEnd.ended,
  ]) {
    _pick(pick);
    if (!_ended.isCompleted) _ended.complete(end);
    MeteorScreenShare._shares.remove(id);
  }
}

class MeteorScreenShare {
  MeteorScreenShare._();

  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/screen_share',
  );

  static final _shares = <int, SystemScreenShare>{};
  static var _lastShare = 0;
  static var _attached = false;

  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// Shows the system's picker and returns the share the user is asked
  /// for. A share still being asked for is cancelled for this one, as the
  /// system has one picker.
  static SystemScreenShare open() {
    _attach();
    final share = SystemScreenShare._(++_lastShare);
    _shares[share.id] = share;
    unawaited(
      _tell('open', {
        'share': share.id,
      }).then((told) => told ? null : share._finish(SystemScreenPick.failed)),
    );
    return share;
  }

  /// Opens the system's settings where the user allows apps to record the
  /// screen.
  static Future<void> openSettings() => _tell('openSettings');

  /// Starts listening to the platform side, and ends what it still
  /// captures for the shares of a Dart side a hot restart replaced, which
  /// nobody is left to stop. For when the app starts, as nothing says that
  /// a screen will be shared again.
  static void attach() {
    if (isSupported) _attach();
  }

  static void _attach() {
    if (_attached) return;
    _attached = true;
    _channel.setMethodCallHandler(_receive);
    unawaited(_tell('forget'));
  }

  static Future<Object?> _receive(MethodCall call) async {
    final arguments = call.arguments;
    if (arguments is! Map) return null;
    final share = _shares[arguments['share']];
    if (share == null) return null;
    switch (call.method) {
      case 'picked':
        switch (arguments['pick']) {
          case 'ready':
            share._pick(SystemScreenPick.ready);
          case 'cancelled':
            share._finish(SystemScreenPick.cancelled);
          case 'denied':
            share._finish(SystemScreenPick.denied);
          default:
            share._finish(SystemScreenPick.failed);
        }
      case 'ended':
        // Only a share that was ready can end, so the pick only matters to
        // one that was not, which has nothing to capture.
        share._finish(SystemScreenPick.failed, switch (arguments['reason']) {
          'ended' => SystemScreenEnd.ended,
          'denied' => SystemScreenEnd.denied,
          _ => SystemScreenEnd.failed,
        });
    }
    return null;
  }

  /// Whether the platform side took the call.
  static Future<bool> _tell(String method, [Object? arguments]) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}
