import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/darwin_platform.dart';

/// The notifications of ringing calls on macOS, through the plugin the
/// messages' notifications go through, which is what the user notification
/// center hands their buttons to.
///
/// The buttons are those of a category the runner registers
/// (`macos/Runner/CallAlerting.swift`), with the labels of the app's
/// language. The system keeps delivered notifications past the app's end, so
/// those an earlier run left, by a crash or a hot restart, are found among
/// them on [start] and taken back; nothing else has to be written down.
///
/// As on Linux, nothing here throws when a notification cannot be shown:
/// the app's own incoming call view is what the user can rely on.
class DarwinCallNotifications implements CallNotifications {
  /// [ready] initializes the plugin, which must be done before it is used.
  DarwinCallNotifications({
    required this._plugin,
    required this._ready,
    Future<void> Function({required String answer, required String decline})?
    registerCategory,
    Future<void> Function(String eventId)? removePushes,
  }) : _registerCategory =
           registerCategory ?? DarwinPlatform.setCallNotificationCategory,
       _removePushes =
           removePushes ?? DarwinPlatform.removeDeliveredEventNotifications;

  /// Named the same in `macos/Runner/CallAlerting.swift`.
  static const categoryIdentifier = 'meteor.incoming_call';
  static const answerAction = 'call.answer';
  static const declineAction = 'call.decline';

  static const _payloadKey = 'call';
  static const _accountKey = 'account';
  static const _roomKey = 'room';

  final FlutterLocalNotificationsPlugin _plugin;
  final Future<void> Function() _ready;
  final Future<void> Function({required String answer, required String decline})
  _registerCategory;
  final Future<void> Function(String eventId) _removePushes;

  @override
  CallNotificationHandlers? get callHandlers => _handlers;

  @override
  set callHandlers(CallNotificationHandlers? handlers) {
    _handlers = handlers;
    if (handlers == null) return;
    final early = _early.toList();
    _early.clear();
    early.forEach(_dispatch);
  }

  CallNotificationHandlers? _handlers;

  /// What the user did before anyone took it, as with a button that started
  /// the app: the system hands it over while the app starts up.
  final List<NotificationResponse> _early = [];

  /// The calls whose notification should be up.
  final Set<String> _wanted = {};

  /// The calls that stopped ringing in this run.
  final Set<String> _closed = {};

  /// Shows and take-backs run one at a time, so that a take-back cannot
  /// overtake the show before it, and none before the leftovers are gone.
  Future<void> _calls = Future.value();

  ({String answer, String decline})? _registeredLabels;

  /// Takes back what an earlier run left. The app must not wait for it.
  Future<void> start() => _enqueue(_removeLeftovers);

  Future<void> _removeLeftovers() async {
    final List<ActiveNotification> delivered;
    try {
      delivered = await _plugin.getActiveNotifications();
    } on PlatformException {
      return;
    }
    for (final notification in delivered) {
      final callId = callIdOf(notification.payload);
      final id = notification.id;
      // Still ringing, so shown again under the same ID.
      if (callId != null && id != null && !_wanted.contains(callId)) {
        await _cancel(id);
      }
    }
  }

  @override
  bool get ringsForCalls => false;

  @override
  Future<bool> showCall({
    required NotifiedCall call,
    required String title,
    required String body,
    required CallNotificationLabels labels,
    required bool ringsHere,
  }) async {
    final callId = call.callId;
    _wanted.add(callId);
    _closed.remove(callId);
    var shown = false;
    await _enqueue(() async {
      // Taken back while the calls before this one ran.
      if (!_wanted.contains(callId)) return;
      final buttons = (answer: labels.answer, decline: labels.decline);
      if (buttons != _registeredLabels) {
        await _registerCategory(answer: labels.answer, decline: labels.decline);
        _registeredLabels = buttons;
      }
      try {
        await _plugin.show(
          id: notificationIdFor(callId),
          title: title,
          body: body,
          notificationDetails: NotificationDetails(
            macOS: DarwinNotificationDetails(
              categoryIdentifier: categoryIdentifier,
              // The app rings for the call itself.
              presentSound: !ringsHere,
              interruptionLevel: InterruptionLevel.timeSensitive,
            ),
          ),
          payload: payloadOf(call),
        );
      } on PlatformException {
        // Not allowed to notify, which the app's own view of the call makes up for.
        return;
      }
      shown = true;
      await _removePushes(callId);
    });
    return shown;
  }

  /// Called for every call that stops ringing, notified of or not: the
  /// notification service extension may have shown its push all the same.
  @override
  Future<void> closeCall(String callId) {
    final shown = _wanted.remove(callId);
    _closed.add(callId);
    return _enqueue(() async {
      if (shown) await _cancel(notificationIdFor(callId));
      await _removePushes(callId);
    });
  }

  Future<void> _cancel(int id) async {
    try {
      await _plugin.cancel(id: id);
    } on PlatformException {
      // Gone already, or never shown.
    }
  }

  /// Hands what the user did with a call's notification to [callHandlers];
  /// `false` for a response to a notification of something else.
  ///
  /// A call no longer ringing is left alone. One this run has not heard of
  /// yet, as the call of a notification an earlier run left, is handed over
  /// all the same, for [callHandlers] to wait until it rings here.
  bool handleResponse(NotificationResponse response) {
    final callId = callIdOf(response.payload);
    if (callId == null) return false;
    if (_closed.contains(callId)) return true;
    if (_handlers == null) {
      _early.add(response);
    } else {
      _dispatch(response);
    }
    return true;
  }

  void _dispatch(NotificationResponse response) {
    final call = notifiedCallOf(response.payload);
    final handlers = _handlers;
    if (call == null || handlers == null || _closed.contains(call.callId)) {
      return;
    }
    switch (response.notificationResponseType) {
      case NotificationResponseType.selectedNotification:
        handlers.onOpened(call, null);
      case NotificationResponseType.selectedNotificationAction:
        switch (response.actionId) {
          case answerAction:
            handlers.onAnswered(call, null);
          case declineAction:
            handlers.onDeclined(call);
        }
      case NotificationResponseType.notificationDismissed:
        break;
    }
  }

  Future<void> _enqueue(Future<void> Function() call) {
    final result = _calls.then((_) => _ready()).then((_) => call());
    _calls = result.catchError((Object _) {});
    return result.catchError((Object _) {});
  }

  /// Stable across runs, so that a later one finds the notification again,
  /// and apart from the IDs of rooms' notifications.
  static int notificationIdFor(String callId) =>
      'call|$callId'.hashCode & 0x7fffffff;

  /// The payload of [call]'s notification, which names its account and
  /// room for a press that comes once another account is in front, or
  /// starts the app with one.
  static String payloadOf(NotifiedCall call) => jsonEncode({
    _payloadKey: call.callId,
    _accountKey: call.accountId,
    _roomKey: call.roomId,
  });

  /// The call a notification's payload names in full, if it is one of a
  /// call.
  static NotifiedCall? notifiedCallOf(String? payload) {
    if (payload == null) return null;
    try {
      return switch (jsonDecode(payload)) {
        {
          _payloadKey: final String callId,
          _roomKey: final String roomId,
          _accountKey: final String? accountId,
        } =>
          (accountId: accountId, roomId: roomId, callId: callId),
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  /// The call a notification's payload names, if it is one of a call.
  static String? callIdOf(String? payload) {
    if (payload == null) return null;
    try {
      return switch (jsonDecode(payload)) {
        {_payloadKey: final String callId} => callId,
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }
}
