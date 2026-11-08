// What tells the user of a call ringing beyond the app's own window: the ring
// itself, the window asking for attention, and a desktop notification with
// buttons to answer and decline. All of it follows the call center's list of
// ringing calls, which Rust's ringing events keep, so each stops once the
// call is answered, declined, taken back or answered on another device.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/linux_notifications.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/notification_record.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/portal_call_notifications.dart';

import 'call_center.dart';

/// Plays the ring of a call, over and over until stopped.
abstract interface class Ringtone {
  Future<void> start();
  Future<void> stop();
}

/// The ring Meteor ships, played through the app's audio player.
class AssetRingtone implements Ringtone {
  static const _asset = 'assets/sounds/ringtone.ogg';

  AudioPlayer? _player;

  @override
  Future<void> start() async {
    if (_player != null) return;
    final player = _player = AudioPlayer();
    try {
      await player.setLoopMode(LoopMode.one);
      await player.setAsset(_asset);
      if (!identical(_player, player)) return;
      // Ends only when the ring is stopped.
      unawaited(player.play().catchError((Object _) {}, test: _isPlayback));
    } on Object catch (error) {
      // Without sound the app and the notification still tell of the call.
      if (!_isPlayback(error)) rethrow;
    }
  }

  static bool _isPlayback(Object error) =>
      error is PlayerException ||
      error is PlayerInterruptedException ||
      error is PlatformException;

  @override
  Future<void> stop() async {
    final player = _player;
    _player = null;
    await player?.dispose();
  }
}

/// The app's window, as far as a call ringing goes.
abstract interface class WindowAttention {
  /// Has the window ask for the user's attention unless it has it already.
  Future<void> request();

  /// Takes the request back.
  Future<void> clear();

  /// Brings the window forward, with the token of the activation that asked
  /// for it, which compositors may require.
  Future<void> present(String? activationToken);
}

/// The window as the GTK runner keeps it.
class LinuxWindowAttention implements WindowAttention {
  const LinuxWindowAttention();

  static const _channel = MethodChannel('cc.lxy.meteor/window_attention');

  @override
  Future<void> request() => _invoke('request');

  @override
  Future<void> clear() => _invoke('clear');

  @override
  Future<void> present(String? activationToken) =>
      _invoke('present', {'activationToken': activationToken});

  static Future<void> _invoke(String method, [Object? arguments]) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // A runner without the channel, as under `flutter test`.
    }
  }
}

/// Where the alerts of ringing calls go on this platform.
class CallAlertOutlets {
  const CallAlertOutlets({
    required this.notifications,
    required this.ringtone,
    required this.attention,
  });

  /// `null` where calls are not notified of.
  final LinuxCallNotifications? notifications;
  final Ringtone ringtone;
  final WindowAttention attention;

  /// Linux only so far. In a Flatpak sandbox, notifications go through the
  /// portal; elsewhere through the notification server the messages use.
  static CallAlertOutlets? forPlatform() {
    if (kIsWeb || !Platform.isLinux) return null;
    return CallAlertOutlets(
      notifications: Platform.environment.containsKey('FLATPAK_ID')
          ? (PortalCallNotifications(
              record: FileNotificationRecord('portal_call_notifications.json'),
            )..start().ignore())
          : NotificationService.instance.linuxNotifications,
      ringtone: AssetRingtone(),
      attention: const LinuxWindowAttention(),
    );
  }
}

/// The alerts of the calls ringing for one call center's account, for as
/// long as it lasts.
class CallAlerts {
  /// [mayNotify] tells whether the user's notification settings allow a
  /// notification now; [onAnswer] and [onDecline] are what the app's answer
  /// and decline buttons do, which the notification's buttons do as well.
  CallAlerts({
    required this._center,
    required this._outlets,
    required this._localizations,
    required this._mayNotify,
    required this._onAnswer,
    required this._onDecline,
  }) {
    _outlets.notifications?.callHandlers = _handlers;
    _center.addListener(_update);
    _update();
  }

  final CallCenter _center;
  final CallAlertOutlets _outlets;
  final AppLocalizations Function() _localizations;
  final bool Function() _mayNotify;
  final void Function(IncomingCall call) _onAnswer;
  final void Function(IncomingCall call) _onDecline;

  late final _handlers = LinuxCallNotificationHandlers(
    onOpened: (callId, token) {
      if (_ringing.containsKey(callId)) {
        unawaited(_outlets.attention.present(token));
      }
    },
    onAnswered: (callId, token) {
      final call = _ringing[callId];
      if (call == null) return;
      unawaited(_outlets.attention.present(token));
      _onAnswer(call);
    },
    onDeclined: (callId) {
      if (_ringing[callId] case final call?) _onDecline(call);
    },
  );

  /// The calls ringing, by the event that rings them.
  var _ringing = <String, IncomingCall>{};

  /// The calls with a notification up or on its way.
  final Set<String> _notified = {};
  var _ringtonePlaying = false;
  var _disposed = false;

  void _update() {
    if (_disposed) return;
    final before = _ringing;
    _ringing = {for (final call in _center.ringing) call.eventId: call};
    for (final callId in before.keys) {
      if (!_ringing.containsKey(callId)) _withdraw(callId);
    }
    if (_ringing.keys.any((callId) => !before.containsKey(callId))) {
      unawaited(_outlets.attention.request());
    } else if (_ringing.isEmpty && before.isNotEmpty) {
      unawaited(_outlets.attention.clear());
    }
    _setRingtone(
      _ringing.values.any((call) => call.kind == IncomingCallKind.ring),
    );
    reconsider();
  }

  /// Notifies of the calls not notified of yet, if the settings allow it
  /// now; called again whenever they or the app's state changes.
  void reconsider() {
    if (_disposed || _outlets.notifications == null || !_mayNotify()) return;
    for (final call in _ringing.values) {
      if (_notified.add(call.eventId)) unawaited(_notify(call));
    }
  }

  void _setRingtone(bool playing) {
    if (playing == _ringtonePlaying) return;
    _ringtonePlaying = playing;
    final ringtone = _outlets.ringtone;
    unawaited(playing ? ringtone.start() : ringtone.stop());
  }

  Future<void> _notify(IncomingCall call) async {
    final notifications = _outlets.notifications;
    if (notifications == null) return;
    final (title, body) = await _describe(call);
    // The call may have stopped ringing while it was looked up.
    if (!_notified.contains(call.eventId)) return;
    // Nor may the settings or the app's state allow it any more, in which
    // case the next reconsideration that finds them allowing it tries again.
    if (_disposed || !_mayNotify()) {
      _notified.remove(call.eventId);
      return;
    }
    final l10n = _localizations();
    await notifications.showCall(
      callId: call.eventId,
      title: title,
      body: body,
      labels: LinuxCallNotificationLabels(
        open: l10n.notificationOpenAction,
        answer: l10n.callAnswer,
        decline: l10n.callDecline,
      ),
      ringsHere: call.kind == IncomingCallKind.ring,
    );
  }

  /// Who calls, and what kind of call it is, as the app tells it.
  Future<(String, String)> _describe(IncomingCall call) async {
    final directory = _center.directory;
    String? callerName;
    CallRoomInfo? room;
    try {
      callerName = (await directory.member(
        call.roomId,
        call.caller,
      ))?.displayName;
    } on HubException {
      // The caller's user ID stands in for the name.
    }
    try {
      room = await directory.room(call.roomId);
    } on HubException {
      // Without the room's name, the notification names the caller only.
    }
    final l10n = _localizations();
    // As in the app: Meteor answers every call with the microphone only.
    final kind = l10n.callIncomingVoice;
    final body = room != null && !room.isDirect
        ? '$kind · ${l10n.callIncomingInRoom(room.name)}'
        : kind;
    return (callerName ?? call.caller, body);
  }

  void _withdraw(String callId) {
    if (_notified.remove(callId)) {
      unawaited(_outlets.notifications?.closeCall(callId));
    }
  }

  void dispose() {
    _disposed = true;
    _center.removeListener(_update);
    final notifications = _outlets.notifications;
    if (identical(notifications?.callHandlers, _handlers)) {
      notifications?.callHandlers = null;
    }
    _notified.toList().forEach(_withdraw);
    if (_ringing.isNotEmpty) unawaited(_outlets.attention.clear());
    _ringing = const {};
    _setRingtone(false);
  }
}
