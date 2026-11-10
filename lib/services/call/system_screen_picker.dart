// Screen sharing through the system's own picker, which macOS has: what the
// user picks there is theirs to share, without the app having been allowed
// to record the screen first.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show MediaStream;
import 'package:meteor_screen_share/meteor_screen_share.dart';

import 'screen_cast_portal.dart';

/// What is captured of a share picked at the system's picker.
typedef SystemPickCapture = ({MediaStream stream, int width, int height});

/// The system's picker as the portal shares are opened at. What the user
/// picked is captured by [capture], not by WebRTC under the share's source.
class SystemScreenPicker implements ScreenCastPortal {
  @visibleForTesting
  SystemScreenPicker();

  /// The picker of the system the app runs on, or `null` where it has
  /// none, as anywhere but on macOS.
  static final SystemScreenPicker? native = MeteorScreenShare.isSupported
      ? SystemScreenPicker()
      : null;

  /// For when the app starts: ends what the system still captures for a
  /// Dart side a hot restart replaced.
  static void attach() => MeteorScreenShare.attach();

  final _shares = <String, SystemScreenShare>{};

  @override
  ScreenCastShare open({bool showCursor = true}) {
    final share = MeteorScreenShare.open();
    final source = 'meteor-system-pick-${share.id}';
    _shares[source] = share;
    unawaited(share.ended.then((_) => _shares.remove(source)));
    return _PickedShare(share, source);
  }

  /// Starts capturing the share with the source id [source].
  ///
  /// Throws [ScreenShareDenied] when the system does not let the app
  /// record, and [ScreenCastFailed] when it fails otherwise or the share
  /// has ended.
  Future<SystemPickCapture> capture(String source) async {
    final share = _shares[source];
    if (share == null) throw const ScreenCastFailed();
    try {
      final captured = await share.capture();
      return (
        stream: captured.stream,
        width: captured.width,
        height: captured.height,
      );
    } on SystemScreenCaptureException catch (error) {
      throw switch (error.error) {
        SystemScreenCaptureError.denied => const ScreenShareDenied(),
        SystemScreenCaptureError.ended ||
        SystemScreenCaptureError.failed => const ScreenCastFailed(),
      };
    }
  }

  /// Opens the system's settings where the user allows apps to record the
  /// screen.
  static Future<void> openSettings() => MeteorScreenShare.openSettings();
}

class _PickedShare implements ScreenCastShare {
  _PickedShare(this._share, this.sourceId);

  final SystemScreenShare _share;

  @override
  final String sourceId;

  @override
  Future<ScreenCastPick> get picked async => switch (await _share.picked) {
    SystemScreenPick.ready => ScreenCastPick.ready,
    SystemScreenPick.cancelled => ScreenCastPick.cancelled,
    SystemScreenPick.denied => ScreenCastPick.denied,
    SystemScreenPick.failed => ScreenCastPick.failed,
  };

  @override
  Future<ScreenCastEnd> get ended async => switch (await _share.ended) {
    SystemScreenEnd.ended => ScreenCastEnd.ended,
    SystemScreenEnd.denied => ScreenCastEnd.denied,
    SystemScreenEnd.failed => ScreenCastEnd.failed,
  };

  @override
  void close() => _share.close();
}
