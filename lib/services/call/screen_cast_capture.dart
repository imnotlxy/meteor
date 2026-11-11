// The screen a room shares, and capturing what the user picks at the
// ScreenCast portal for it: one portal share for each time the user asks to
// share, closed as soon as that share is not wanted any more.
import 'dart:async';

import 'screen_cast_portal.dart';
import 'screen_share_slot.dart';

/// The user was asked what to share and picked nothing, or the share was
/// given up while they were asked. Nothing failed.
class ScreenShareCancelled implements Exception {
  const ScreenShareCancelled();

  @override
  String toString() => 'ScreenShareCancelled';
}

/// Watches a source the app named, where its capture tells nobody when the
/// source goes away.
abstract interface class ScreenShareSourceWatcher {
  ScreenShareSourceWatch watch(String source);
}

abstract interface class ScreenShareSourceWatch {
  /// Completes when the source went away, also when it had before it was
  /// watched, and when the watch is closed.
  Future<void> get gone;

  void close();
}

/// What is captured of a portal share, and the share it lasts as long as.
class ScreenCastCapture<T> {
  const ScreenCastCapture(this.tracks, this.share);

  final T tracks;
  final ScreenCastShare share;
}

/// Asks the portal for a screen, one question at a time.
class ScreenCastCapturer {
  ScreenCastCapturer(this._portal);

  /// `null` where screens are not shared through the portal.
  final ScreenCastPortal? _portal;

  /// The share the user is asked for or that is being captured.
  ScreenCastShare? _starting;

  /// Opens a share and, once the user picked what to share, captures it
  /// with [capture], which is given the source WebRTC lists it under. A
  /// share still starting is given up for this one.
  ///
  /// Throws [ScreenShareCancelled] when the user picks nothing or [giveUp]
  /// came before they picked, [ScreenShareDenied] when the system does not
  /// let the app record, and [ScreenCastFailed] when the portal fails or
  /// there is none. A share that is not captured is closed, and what is
  /// captured of a share [giveUp] closed meanwhile is the caller's to
  /// release.
  Future<ScreenCastCapture<T>> capture<T>(
    Future<T> Function(String source) capture,
  ) async {
    giveUp();
    final share = _portal?.open();
    if (share == null) throw const ScreenCastFailed();
    _starting = share;
    try {
      switch (await share.picked) {
        case ScreenCastPick.cancelled:
          throw const ScreenShareCancelled();
        case ScreenCastPick.denied:
          throw const ScreenShareDenied();
        case ScreenCastPick.failed:
          throw const ScreenCastFailed();
        case ScreenCastPick.ready:
      }
      return ScreenCastCapture(await capture(share.sourceId), share);
    } on Object {
      share.close();
      rethrow;
    } finally {
      if (identical(_starting, share)) _starting = null;
    }
  }

  /// Closes the share that is starting: the system's dialog if the user
  /// has not answered yet, and the session and stream of one being
  /// captured.
  void giveUp() {
    _starting?.close();
    _starting = null;
  }
}

/// The screen share of a room: one at a time, of the source the app names
/// or of what the user picks at the portal, [T] being its tracks.
class RoomScreenShare<T extends Object> {
  RoomScreenShare({
    required ScreenCastPortal? portal,
    required Future<void> Function(T tracks) publish,
    required Future<void> Function(T tracks) unpublish,
    required Future<void> Function(T tracks) release,
    this.sources,
    this.onLost,
  }) : _portal = ScreenCastCapturer(portal) {
    _slot = ScreenShareSlot(
      publish: (shared) => publish(shared.tracks),
      // The share is closed last: the capture that stops closes it as well,
      // and this is for one that did not.
      unpublish: (shared) async {
        await unpublish(shared.tracks);
        shared.close();
      },
      // Closed first, as a share given up must not record until its tracks
      // have stopped.
      release: (shared) async {
        shared.close();
        await release(shared.tracks);
      },
    );
  }

  final ScreenCastCapturer _portal;

  /// Ends the share of a source the app named once the source goes away,
  /// where nothing else would.
  final ScreenShareSourceWatcher? sources;

  /// Told when the system ended what was shared for something that went
  /// wrong, once it is not sent any more.
  final void Function(ScreenCastEnd end)? onLost;
  late final ScreenShareSlot<_SharedScreen<T>> _slot;

  /// Changes with each share asked for or stopped, so that one the system
  /// ended is not told as lost once the user has moved on.
  var _asked = 0;

  bool get sharing => _slot.sharing;

  /// Shares what [capture] makes of [source], or with `null` of the source
  /// of what the user picks at the portal, in place of what is shared now.
  /// A share the system ends, as when its screen goes away or the user
  /// stops it from the desktop, and one of a named source that [sources]
  /// sees go away, is taken back like one [stop] ended, and
  /// one it ends for something that went wrong is told as lost.
  ///
  /// Sharing nothing because the user picked nothing, or because [stop] or
  /// another start came first, is no error. Throws [ScreenShareDenied],
  /// [ScreenCastFailed], and what [capture] and publishing throw.
  Future<void> start(
    Future<T> Function(String source) capture, {
    String? source,
  }) async {
    _portal.giveUp();
    final asked = ++_asked;
    _SharedScreen<T>? shared;
    try {
      await _slot.start(() async {
        if (source != null) {
          // Watched from before the capture, so that a source that goes
          // away meanwhile is not missed.
          final watch = sources?.watch(source);
          try {
            return shared = _SharedScreen(
              await capture(source),
              ended: watch?.gone.then((_) => ScreenCastEnd.ended),
              close: watch?.close,
            );
          } on Object {
            watch?.close();
            rethrow;
          }
        }
        final picked = await _portal.capture(capture);
        return shared = _SharedScreen(
          picked.tracks,
          ended: picked.share.ended,
          close: picked.share.close,
        );
      });
    } on ScreenShareCancelled {
      return;
    }
    final started = shared;
    unawaited(
      started?.ended?.then((end) async {
        await _slot.end(started);
        if (end != ScreenCastEnd.ended && asked == _asked) onLost?.call(end);
      }),
    );
  }

  /// Ends the share there is, and gives up one still starting, whether the
  /// system asks what to share, it is being captured or being sent: its
  /// portal share is closed at once.
  Future<void> stop() {
    _asked++;
    _portal.giveUp();
    return _slot.stop();
  }

  /// Like [stop], and nothing is shared from here on.
  Future<void> close() {
    _asked++;
    _portal.giveUp();
    return _slot.close();
  }
}

class _SharedScreen<T> {
  const _SharedScreen(this.tracks, {this.ended, this._close});

  final T tracks;

  /// Completes when the system ended what is shared, or it was closed.
  final Future<ScreenCastEnd>? ended;
  final void Function()? _close;

  /// Closes the portal share or the watch of the source.
  void close() => _close?.call();
}
