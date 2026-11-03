import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/services/native/hub.dart';

/// Tells a room when the user is typing in its composer.
///
/// The first change sends a notice right away; while the user keeps typing it
/// is renewed at most once per [renewInterval], shorter than the notice's
/// timeout in Rust so the indicator does not flicker. The notice is withdrawn
/// after [idleTimeout] without changes, when the composer is emptied, and on
/// [stop] (sending, leaving the room). Notices expire on the server anyway,
/// so a failed one is not retried.
///
/// Notices to one room are sent one after another, even across senders, so a
/// slow notice that the user is typing cannot land after the one withdrawing
/// it.
class TypingNoticeSender {
  TypingNoticeSender(
    this.roomId, {
    Future<void> Function(String roomId, {required bool typing})? send,
    this.renewInterval = const Duration(seconds: 4),
    this.idleTimeout = const Duration(seconds: 5),
  }) : _send = send ?? Hub.sendTypingNotice;

  final String roomId;
  final Duration renewInterval;
  final Duration idleTimeout;
  final Future<void> Function(String roomId, {required bool typing}) _send;

  static final Map<String, Future<void>> _lastNoticeByRoom = {};

  /// A test's fake clock stops with the test, so a notice it left queued
  /// would never settle and hold up every later notice to the same room.
  @visibleForTesting
  static void forgetQueuedNotices() => _lastNoticeByRoom.clear();

  bool _isEnabled = true;
  bool _isTyping = false;
  String _lastText = '';
  Timer? _renewTimer;
  Timer? _idleTimer;

  /// Whether notices are sent at all, following the "Send typing
  /// notifications" setting. Turning it off withdraws a notice in effect.
  bool get isEnabled => _isEnabled;
  set isEnabled(bool isEnabled) {
    if (_isEnabled == isEnabled) {
      return;
    }
    _isEnabled = isEnabled;
    if (!isEnabled) {
      stop();
    }
  }

  /// Reports the composer's text; selection changes and the like are ignored.
  void composerChanged(String text) {
    if (text == _lastText) {
      return;
    }
    _lastText = text;
    if (!_isEnabled) {
      return;
    }
    if (text.trim().isEmpty) {
      stop();
      return;
    }
    _idleTimer?.cancel();
    _idleTimer = Timer(idleTimeout, stop);
    if (_renewTimer?.isActive ?? false) {
      return;
    }
    _renewTimer = Timer(renewInterval, () {});
    _isTyping = true;
    _notify(typing: true);
  }

  void stop() {
    _idleTimer?.cancel();
    _renewTimer?.cancel();
    if (!_isTyping) {
      return;
    }
    _isTyping = false;
    _notify(typing: false);
  }

  /// Stops and forgets the composer text, e.g. once it was sent or replaced
  /// by another draft, so that the next change counts as typing again.
  void reset([String text = '']) {
    _lastText = text;
    stop();
  }

  void _notify({required bool typing}) {
    final previous = _lastNoticeByRoom[roomId];
    final notice = previous == null
        ? _deliver(typing: typing)
        : previous.then((_) => _deliver(typing: typing));
    _lastNoticeByRoom[roomId] = notice;
    unawaited(
      notice.whenComplete(() {
        if (identical(_lastNoticeByRoom[roomId], notice)) {
          _lastNoticeByRoom.remove(roomId);
        }
      }),
    );
  }

  Future<void> _deliver({required bool typing}) async {
    // Withdrawn while it waited for its turn, it would only bring the
    // indicator back.
    if (typing && !_isTyping) {
      return;
    }
    try {
      await _send(roomId, typing: typing);
    } catch (_) {
      // The indicator is cosmetic and times out on its own.
    }
  }
}
