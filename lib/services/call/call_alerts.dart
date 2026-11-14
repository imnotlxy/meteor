// What tells the user of a call ringing beyond the app's own window: the ring
// itself, the window asking for attention, and a desktop notification with
// buttons to answer and decline; on macOS also a panel over every window,
// which `CallPanelAlerts` keeps. All of it follows the call center's list of
// ringing calls, which Rust's ringing events keep, so each stops once the
// call is answered, declined, taken back or answered on another device.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/notification_record.dart';
import 'package:meteor/services/notification_service.dart';
import 'package:meteor/services/portal_call_notifications.dart';

import 'call_center.dart';
import 'call_notifications.dart';
import 'call_panel.dart';

/// Plays the ring of a call, over and over until stopped.
abstract interface class Ringtone {
  Future<void> start();
  Future<void> stop();
}

/// The ring Meteor ships, played through the app's audio player.
class AssetRingtone implements Ringtone {
  /// [asset] in a format the platform's player decodes: AVFoundation, which
  /// plays it on Apple platforms, knows no Ogg.
  AssetRingtone({this.asset = oggAsset});

  static const oggAsset = 'assets/sounds/phone_incoming_call.ogg';
  static const aacAsset = 'assets/sounds/phone_incoming_call.m4a';

  final String asset;

  AudioPlayer? _player;

  @override
  Future<void> start() async {
    if (_player != null) return;
    final player = _player = AudioPlayer();
    try {
      await player.setLoopMode(LoopMode.one);
      await player.setAsset(asset);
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

/// The window as the runner keeps it, the GTK one on Linux, the Cocoa one
/// on macOS and the Win32 one on Windows.
class RunnerWindowAttention implements WindowAttention {
  const RunnerWindowAttention();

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

/// Whether the alerts of a call ringing with [kind] tell the user of it on
/// this platform, in place of a notification of its message: Android rings
/// in the system for a ring alone, the desktops notify of every call.
bool callAlertsTellOf(IncomingCallKind kind) {
  if (kIsWeb) return false;
  if (Platform.isAndroid) return kind == IncomingCallKind.ring;
  return Platform.isLinux || Platform.isMacOS || Platform.isWindows;
}

/// Where the alerts of ringing calls go on this platform.
class CallAlertOutlets {
  const CallAlertOutlets({
    required this.notifications,
    required this.ringtone,
    required this.attention,
    this.panel,
  });

  /// `null` where calls are not notified of.
  final CallNotifications? notifications;
  final Ringtone ringtone;
  final WindowAttention attention;

  /// macOS only: its notifications leave the screen after a few seconds.
  final CallPanel? panel;

  /// Linux, macOS and Windows. In a Flatpak sandbox, notifications go
  /// through the portal; elsewhere through the notification server, center
  /// or toasts the messages use.
  static CallAlertOutlets? forPlatform() {
    if (kIsWeb) return null;
    if (Platform.isMacOS || Platform.isWindows) {
      const attention = RunnerWindowAttention();
      // The runner outlives a hot restart, and with it the Dock icon's
      // bouncing or the taskbar button's flashing for a call of the run
      // before.
      unawaited(attention.clear());
      final panel = Platform.isMacOS ? RunnerCallPanel() : null;
      // As does the panel of such a call.
      unawaited(panel?.close());
      final service = NotificationService.instance;
      return CallAlertOutlets(
        notifications: Platform.isMacOS
            ? (service.darwinCallNotifications?..start().ignore())
            : (service.windowsCallNotifications?..start().ignore()),
        ringtone: AssetRingtone(asset: AssetRingtone.aacAsset),
        attention: attention,
        panel: panel,
      );
    }
    if (!Platform.isLinux) return null;
    return CallAlertOutlets(
      notifications: Platform.environment.containsKey('FLATPAK_ID')
          ? (PortalCallNotifications(
              record: FileNotificationRecord('portal_call_notifications.json'),
            )..start().ignore())
          : NotificationService.instance.linuxNotifications,
      ringtone: AssetRingtone(),
      attention: const RunnerWindowAttention(),
    );
  }
}

/// The alerts of the calls ringing for one call center's account, for as
/// long as it lasts.
class CallAlerts {
  /// [mayNotify] tells whether the user's notification settings allow a
  /// notification now; [onAnswer] and [onDecline] are what the app's answer
  /// and decline buttons do, which the notification's buttons do as well.
  /// What the user does with the notification of another account's call,
  /// one of a switch or an earlier run, goes to [elsewhere].
  CallAlerts({
    required this._center,
    required this._outlets,
    required this._localizations,
    required this._mayNotify,
    required this._onAnswer,
    required this._onDecline,
    required this._elsewhere,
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
  final CallNotificationHandlers _elsewhere;

  /// What the buttons of a notification or the panel do with a call of
  /// this account, or hand to `elsewhere` for one of another.
  CallNotificationHandlers get handlers => _handlers;

  late final _handlers = CallNotificationHandlers(
    onOpened: (call, token) => _isElsewhere(call)
        ? _elsewhere.onOpened(call, token)
        : _act(
            call.callId,
            (_) => unawaited(_outlets.attention.present(token)),
          ),
    onAnswered: (call, token) => _isElsewhere(call)
        ? _elsewhere.onAnswered(call, token)
        : _act(call.callId, (ringing) {
            unawaited(_outlets.attention.present(token));
            _onAnswer(ringing);
          }),
    onDeclined: (call) => _isElsewhere(call)
        ? _elsewhere.onDeclined(call)
        : _act(call.callId, _onDecline),
  );

  /// A call whose notification names no account is one of an earlier
  /// version, which only ever notified of the account in front.
  bool _isElsewhere(NotifiedCall call) {
    final accountId = call.accountId;
    return accountId != null && accountId != _center.accountId;
  }

  /// Answers the call of [callId] if it rings here, as the notification of
  /// another account's call asked of the switch to this one. The account
  /// kept running while another was in front, so a call missing from the
  /// first list it tells of stopped ringing before the press, and is not
  /// answered should it ring again later.
  void answerOnceRinging(String callId) {
    _answerAfterSwitch = callId;
    _answerSwitchedCall();
  }

  String? _answerAfterSwitch;

  void _answerSwitchedCall() {
    final callId = _answerAfterSwitch;
    if (callId == null || !_center.ringingKnown) return;
    _answerAfterSwitch = null;
    if (_ringing[callId] case final call?) _onAnswer(call);
  }

  /// What the user did with the notification of a call not ringing here
  /// yet: one an earlier run notified of, whose button started the app
  /// before its ringing came back.
  final Map<String, void Function(IncomingCall call)> _waitingActions = {};

  void _act(String callId, void Function(IncomingCall call) action) {
    if (_ringing[callId] case final call?) {
      action(call);
    } else if (!_rang.contains(callId)) {
      _waitingActions[callId] = action;
    }
  }

  /// The calls that rang and stopped, whose buttons are too late.
  final Set<String> _rang = {};

  /// The calls ringing, by the event that rings them.
  var _ringing = <String, IncomingCall>{};

  /// The calls with a notification up or on its way, each with the round
  /// of notifying it is in: a call that stops ringing and rings again under
  /// the same event is notified of anew, and what the round before finds
  /// out once it is over is no longer the call's.
  final Map<String, Object> _notified = {};

  /// The calls whose notification is up and rings with the system's sound,
  /// where the desktop [CallNotifications.ringsForCalls].
  final Set<String> _ringingOnDesktop = {};
  var _ringtonePlaying = false;
  var _disposed = false;

  void _update() {
    if (_disposed) return;
    final before = _ringing;
    _ringing = {for (final call in _center.ringing) call.eventId: call};
    for (final callId in before.keys) {
      if (!_ringing.containsKey(callId)) {
        _rang.add(callId);
        _withdraw(callId);
      }
    }
    if (_ringing.keys.any((callId) => !before.containsKey(callId))) {
      unawaited(_outlets.attention.request());
    } else if (_ringing.isEmpty && before.isNotEmpty) {
      unawaited(_outlets.attention.clear());
    }
    _refreshRingtone();
    reconsider();
    // An action may change what rings, and update anew before it returns.
    for (final callId in _waitingActions.keys.toList()) {
      final call = _ringing[callId];
      if (_disposed || call == null) continue;
      _waitingActions.remove(callId)?.call(call);
    }
    if (!_disposed) _answerSwitchedCall();
  }

  /// Notifies of the calls not notified of yet, if the settings allow it
  /// now; called again whenever they or the app's state changes.
  void reconsider() {
    if (_disposed || _outlets.notifications == null || !_mayNotify()) return;
    for (final call in _ringing.values) {
      if (_notified.containsKey(call.eventId)) continue;
      final round = _notified[call.eventId] = Object();
      unawaited(_notify(call, round));
    }
  }

  /// Rings for the calls that ring here and that no notification rings for
  /// already.
  void _refreshRingtone() => _setRingtone(
    _ringing.values.any(
      (call) =>
          call.kind == IncomingCallKind.ring &&
          !_ringingOnDesktop.contains(call.eventId),
    ),
  );

  void _setRingtone(bool playing) {
    if (playing == _ringtonePlaying) return;
    _ringtonePlaying = playing;
    final ringtone = _outlets.ringtone;
    unawaited(playing ? ringtone.start() : ringtone.stop());
  }

  Future<void> _notify(IncomingCall call, Object round) async {
    final notifications = _outlets.notifications;
    if (notifications == null) return;
    bool isCurrent() => identical(_notified[call.eventId], round);
    final caller = await describeCaller(_center.directory, call);
    // The call may have stopped ringing while it was looked up.
    if (!isCurrent()) return;
    // Nor may the settings or the app's state allow it any more, in which
    // case the next reconsideration that finds them allowing it tries again.
    if (_disposed || !_mayNotify()) {
      _notified.remove(call.eventId);
      return;
    }
    final l10n = _localizations();
    final shown = await notifications.showCall(
      call: (
        accountId: _center.accountId,
        roomId: call.roomId,
        callId: call.eventId,
      ),
      title: caller.name,
      body: incomingCallSubtitle(_localizations(), caller.room),
      labels: CallNotificationLabels(
        open: l10n.notificationOpenAction,
        answer: l10n.callAnswer,
        decline: l10n.callDecline,
      ),
      ringsHere: call.kind == IncomingCallKind.ring,
    );
    // A notification the desktop could not show leaves the ringing to the
    // app, which rang until the notification was up, so the call is never
    // silent in between.
    if (_disposed ||
        !shown ||
        !notifications.ringsForCalls ||
        call.kind != IncomingCallKind.ring ||
        !isCurrent()) {
      return;
    }
    _ringingOnDesktop.add(call.eventId);
    _refreshRingtone();
  }

  /// Also for a call never notified of here, whose push the system may
  /// have shown all the same.
  void _withdraw(String callId) {
    _notified.remove(callId);
    _ringingOnDesktop.remove(callId);
    unawaited(_outlets.notifications?.closeCall(callId));
  }

  void dispose() {
    _disposed = true;
    _center.removeListener(_update);
    final notifications = _outlets.notifications;
    if (identical(notifications?.callHandlers, _handlers)) {
      notifications?.callHandlers = null;
    }
    _notified.keys.toList().forEach(_withdraw);
    if (_ringing.isNotEmpty) unawaited(_outlets.attention.clear());
    _ringing = const {};
    _setRingtone(false);
  }
}

/// Who calls, the room of the call and the picture to show for the caller.
typedef CallerDescription = ({
  String name,
  CallRoomInfo? room,
  String? avatarUrl,
});

/// Who calls on [call], as the app tells it.
Future<CallerDescription> describeCaller(
  CallDirectory directory,
  IncomingCall call,
) async {
  RoomMemberProfile? member;
  CallRoomInfo? room;
  try {
    member = await directory.member(call.roomId, call.caller);
  } on HubException {
    // The caller's user ID stands in for the name.
  }
  try {
    room = await directory.room(call.roomId);
  } on HubException {
    // Without the room's name, the call is told of by its caller only.
  }
  return (
    name: member?.displayName ?? call.caller,
    room: room,
    avatarUrl: member?.avatarUrl ?? room?.avatarUrl,
  );
}

/// What kind of call it is, and where, as the app tells it.
String incomingCallSubtitle(AppLocalizations l10n, CallRoomInfo? room) {
  // As in the app: Meteor answers every call with the microphone only.
  final kind = l10n.callIncomingVoice;
  return room != null && !room.isDirect
      ? '$kind · ${l10n.callIncomingInRoom(room.name)}'
      : kind;
}
