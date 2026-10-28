import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/services/native/hub.dart';

/// Reports the signed-in user's presence: online while the app is in the
/// foreground and in use, idle when backgrounded or after [idleTimeout]
/// without input, and offline when "Share online status" is turned off.
class OwnPresenceReporter {
  OwnPresenceReporter({
    required this.settings,
    this.idleTimeout = const Duration(minutes: 5),
    Future<void> Function(PresenceState presence)? send,
    DateTime Function()? now,
  }) : _send = send ?? Hub.setOwnPresence,
       _now = now ?? DateTime.now {
    _lastInputAt = _now();
  }

  final AppSettingsController settings;
  final Duration idleTimeout;
  final Future<void> Function(PresenceState presence) _send;
  final DateTime Function() _now;

  bool _isInForeground = true;
  bool _isIdle = false;
  late DateTime _lastInputAt;
  Timer? _idleTimer;
  PresenceState? _lastSent;

  /// What to report for the given app state.
  static PresenceState presenceFor({
    required bool sharingEnabled,
    required bool isInForeground,
    required bool isIdle,
  }) {
    if (!sharingEnabled) {
      return PresenceState.offline;
    }
    if (!isInForeground || isIdle) {
      return PresenceState.unavailable;
    }
    return PresenceState.online;
  }

  void start() {
    settings.addListener(_update);
    HardwareKeyboard.instance.addHandler(_handleKeyEvent);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_handlePointerEvent);
    _scheduleIdleCheck(idleTimeout);
    _update();
  }

  void dispose() {
    settings.removeListener(_update);
    HardwareKeyboard.instance.removeHandler(_handleKeyEvent);
    GestureBinding.instance.pointerRouter.removeGlobalRoute(
      _handlePointerEvent,
    );
    _idleTimer?.cancel();
  }

  void setLifecycle(AppLifecycleState state) {
    // `inactive` is a focus loss on desktop and a transient state on mobile;
    // the app is still on screen in both cases.
    final isInForeground =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (isInForeground == _isInForeground) {
      return;
    }
    _isInForeground = isInForeground;
    if (isInForeground) {
      _registerInput();
    }
    _update();
  }

  /// A new session does not know what was reported for the previous one.
  void sessionStarted() {
    _lastSent = null;
    _update();
  }

  bool _handleKeyEvent(KeyEvent event) {
    _registerInput();
    return false;
  }

  void _handlePointerEvent(PointerEvent event) {
    if (event is PointerDownEvent ||
        event is PointerHoverEvent ||
        event is PointerScrollEvent) {
      _registerInput();
    }
  }

  /// Runs for every pointer move, so it only records the time; the idle
  /// timer checks it lazily.
  void _registerInput() {
    _lastInputAt = _now();
    if (_isIdle) {
      _isIdle = false;
      _scheduleIdleCheck(idleTimeout);
      _update();
    }
  }

  void _scheduleIdleCheck(Duration delay) {
    _idleTimer?.cancel();
    _idleTimer = Timer(delay, _checkIdle);
  }

  void _checkIdle() {
    final idleFor = _now().difference(_lastInputAt);
    if (idleFor < idleTimeout) {
      _scheduleIdleCheck(idleTimeout - idleFor);
      return;
    }
    _isIdle = true;
    _update();
  }

  void _update() {
    if (!settings.hasLoaded) {
      return;
    }
    final presence = presenceFor(
      sharingEnabled: settings.shareOnlineStatus,
      isInForeground: _isInForeground,
      isIdle: _isIdle,
    );
    if (presence == _lastSent) {
      return;
    }
    _lastSent = presence;
    unawaited(_report(presence));
  }

  Future<void> _report(PresenceState presence) async {
    try {
      await _send(presence);
    } on HubException {
      if (_lastSent == presence) {
        _lastSent = null;
      }
    }
  }
}
