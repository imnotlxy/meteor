// Screen sharing on Android, where the system asks the user whether the
// screen may be captured and lets a foreground service that holds the
// screen capture it.
//
// A share asks the user, then has the call's service hold the screen, and
// only then is ready for WebRTC to capture, with the consent the user just
// gave. Each share asks anew. The system's own dialog cannot be closed, so
// a share closed while it asks leaves the dialog to the user and drops the
// answer. WebRTC asks through the app's screen and stays silent when that
// is not there to ask, or goes away, so a share takes from the screen
// itself that no answer comes.
import 'dart:async';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:meteor_telecom/meteor_telecom.dart';

import 'screen_cast_portal.dart';

/// What Android does for a screen share.
abstract interface class MediaProjectionSystem {
  /// Whether the user can be asked for [share] now.
  Future<bool> canAsk(int share);

  /// Asks the user whether the screen may be captured, for the capture
  /// that comes next. Reaches WebRTC, so only under a `CallMediaLease`.
  /// May never complete, which [unanswered] tells.
  Future<bool> askUser();

  /// The shares of [canAsk] whose question got lost. Tells of answered ones
  /// too, after the answer.
  Stream<int> get unanswered;

  /// Has the call's service hold the screen for [share]; `false` if it
  /// does not.
  Future<bool> hold(int share);

  /// Lets go of the screen held for [share].
  Future<void> release(int share);

  /// The shares whose capture ended without the app stopping it, which
  /// are released already.
  Stream<int> get ended;
}

class AndroidMediaProjection implements MediaProjectionSystem {
  const AndroidMediaProjection();

  @override
  Future<bool> canAsk(int share) =>
      MeteorTelecom.instance.startScreenConsent(share);

  @override
  Future<bool> askUser() => webrtc.Helper.requestCapturePermission();

  @override
  Stream<int> get unanswered => MeteorTelecom.instance.screenConsentsOver;

  @override
  Future<bool> hold(int share) =>
      MeteorTelecom.instance.startScreenShare(share);

  @override
  Future<void> release(int share) =>
      MeteorTelecom.instance.stopScreenShare(share);

  @override
  Stream<int> get ended => MeteorTelecom.instance.screenSharesEnded;
}

/// Opens the screen shares of Android, in the shape of those of the
/// ScreenCast portal: the system asks in both.
class MediaProjectionShares implements ScreenCastPortal {
  MediaProjectionShares(this._system);

  /// The shares of the system the app runs on, or `null` off Android.
  static final MediaProjectionShares? native = Platform.isAndroid
      ? MediaProjectionShares(const AndroidMediaProjection())
      : null;

  final MediaProjectionSystem _system;
  var _shares = 0;

  @override
  ScreenCastShare open({bool showCursor = true}) =>
      _MediaProjectionShare(_system, ++_shares).._ask();
}

class _MediaProjectionShare implements ScreenCastShare {
  _MediaProjectionShare(this._system, this._id);

  final MediaProjectionSystem _system;
  final int _id;
  final _picked = Completer<ScreenCastPick>();
  final _ended = Completer<ScreenCastEnd>();
  StreamSubscription<int>? _unanswered;
  StreamSubscription<int>? _endings;

  /// Whether the service was asked to hold the screen, which is then let
  /// go of when the share closes.
  var _held = false;

  /// Android captures the one screen the user agreed to, under no name.
  @override
  String get sourceId => '';

  @override
  Future<ScreenCastPick> get picked => _picked.future;

  @override
  Future<ScreenCastEnd> get ended => _ended.future;

  Future<void> _ask() async {
    try {
      _unanswered = _system.unanswered
          .where((share) => share == _id)
          .listen((_) => _finish(ScreenCastPick.cancelled));
      if (!await _system.canAsk(_id)) {
        _finish(ScreenCastPick.cancelled);
        return;
      }
      if (_ended.isCompleted) return;
      final agreed = await _system.askUser();
      unawaited(_unanswered?.cancel());
      if (_ended.isCompleted) return;
      if (!agreed) {
        _finish(ScreenCastPick.cancelled);
        return;
      }
      // Ended while the service takes the screen, the share was stopped
      // from the call's notification, or its call is over.
      _endings = _system.ended
          .where((share) => share == _id)
          .listen((_) => _finish(ScreenCastPick.cancelled));
      _held = true;
      if (await _system.hold(_id)) {
        _pick(ScreenCastPick.ready);
      } else {
        _held = false;
        _finish(ScreenCastPick.failed);
      }
    } on Object {
      _release();
      _finish(ScreenCastPick.failed);
    }
  }

  @override
  void close() {
    if (_ended.isCompleted) return;
    _release();
    _finish(ScreenCastPick.cancelled);
  }

  void _release() {
    if (!_held) return;
    _held = false;
    _system.release(_id).ignore();
  }

  void _pick(ScreenCastPick pick) {
    if (!_picked.isCompleted) _picked.complete(pick);
  }

  /// A share that ends before it was ready has nothing to capture, and
  /// what it is told to be then; one that was ready only ends.
  void _finish(ScreenCastPick pick) {
    _pick(pick);
    if (!_ended.isCompleted) _ended.complete(ScreenCastEnd.ended);
    unawaited(_unanswered?.cancel());
    unawaited(_endings?.cancel());
  }
}
