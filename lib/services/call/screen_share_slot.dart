// The one screen share a room has, each started by the user and ended by
// them or by the connection it was started on going away.
import 'dart:async';

/// Holds the capture of [T] the room shares. The user consents to one
/// share, so a share given up while the system still asks what to share is
/// released as soon as the capture arrives, one given up while it is being
/// sent is released at once, and one [stop] ended is never sent again.
class ScreenShareSlot<T extends Object> {
  ScreenShareSlot({
    required this.publish,
    required this.unpublish,
    required this.release,
  });

  /// Sends a capture; throws if it cannot, leaving it to be released.
  final Future<void> Function(T capture) publish;

  /// Stops sending a capture and releases it. Also given a capture that
  /// was released while [publish] had not returned, once it has.
  final Future<void> Function(T capture) unpublish;

  /// Releases a capture that is not sent, or not yet.
  final Future<void> Function(T capture) release;

  T? _shared;

  /// The capture [publish] has not returned for.
  T? _publishing;

  /// Changes with each share started or given up, so that a start that
  /// returns afterwards knows it is no longer wanted.
  var _attempt = 0;
  var _closed = false;

  bool get sharing => _shared != null;

  /// Shares what [capture] returns, once it does, in place of what is
  /// shared now. Returns whether it is shared: not if [stop] or another
  /// start came meanwhile, whatever became of the capture then.
  Future<bool> start(Future<T> Function() capture) async {
    if (_closed) return false;
    final attempt = ++_attempt;
    await _takeBack();
    bool wanted() => attempt == _attempt && !_closed;
    if (!wanted()) return false;
    final T captured;
    try {
      captured = await capture();
    } on Object {
      if (!wanted()) return false;
      rethrow;
    }
    if (!wanted()) {
      await release(captured);
      return false;
    }
    _publishing = captured;
    try {
      await publish(captured);
    } on Object {
      if (!identical(_publishing, captured)) return false;
      _publishing = null;
      await release(captured);
      rethrow;
    }
    if (!identical(_publishing, captured)) {
      await unpublish(captured);
      return false;
    }
    _publishing = null;
    _shared = captured;
    return true;
  }

  /// Ends the share there is, and gives up one still starting.
  Future<void> stop() async {
    _attempt++;
    await _takeBack();
  }

  /// Ends the share of [capture] if that is what is shared, as when the
  /// system ended it. A share started since is left alone.
  Future<void> end(T capture) async {
    if (!identical(_shared, capture)) return;
    _shared = null;
    await unpublish(capture);
  }

  /// Like [stop], and nothing is shared from here on.
  Future<void> close() {
    _closed = true;
    return stop();
  }

  Future<void> _takeBack() async {
    final publishing = _publishing;
    final shared = _shared;
    _publishing = null;
    _shared = null;
    if (publishing != null) await release(publishing);
    if (shared != null) await unpublish(shared);
  }
}
