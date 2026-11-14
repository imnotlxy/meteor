import 'dart:async';
import 'dart:convert';

import 'package:meteor/models/json.dart';
import 'package:meteor/services/call/call_notifications.dart';

/// Shows and takes back toasts by their ID, after the notifications plugin
/// is ready, one call at a time.
abstract interface class WindowsToasts {
  /// Completes with whether Windows took the toast.
  Future<bool> show(int id, String xml);

  Future<void> cancel(int id);

  /// The app's toasts in the Action Center, from this run or one before.
  Future<List<DeliveredToast>> delivered();
}

/// A toast the Action Center holds: its ID and the `launch` argument it was
/// shown with.
typedef DeliveredToast = ({int id, String? launch});

/// The toasts of ringing calls on Windows, one per call, in the
/// `incomingCall` scenario with buttons to answer and decline.
///
/// Their clicks come back through the toast activator the message toasts
/// use, see [handleActivation], also when a toast outlived the app and
/// starts it again: a press that arrives before anyone handles it waits for
/// the next [callHandlers], each call's apart from the others'.
///
/// Only the account in front notifies of its calls, but the user may switch
/// accounts while a toast is up or a press is on its way, and the same call
/// may ring for two accounts in one room. So each toast's tag and payload
/// name its call's account and room, which the [callHandlers] are given.
///
/// Toasts stay in the Action Center after the app ends, so those an earlier
/// run left, by a crash or a hot restart, are found among them on [start]
/// and taken back; nothing else has to be written down.
class WindowsCallNotifications implements CallNotifications {
  /// [accountInFront] tells the account whose calls are notified of now,
  /// whose toasts of an earlier run are taken back when its calls stop.
  WindowsCallNotifications({
    required this._toasts,
    required this._accountInFront,
  });

  final WindowsToasts _toasts;
  final String? Function() _accountInFront;

  /// Each call with a toast up or on its way.
  final Map<String, NotifiedCall> _wanted = {};

  /// The presses nobody could handle when they came, the last of each call.
  final Map<_CallKey, _Activation> _undelivered = {};

  CallNotificationHandlers? _callHandlers;

  @override
  CallNotificationHandlers? get callHandlers => _callHandlers;

  @override
  set callHandlers(CallNotificationHandlers? handlers) {
    _callHandlers = handlers;
    if (handlers == null) return;
    for (final key in _undelivered.keys.toList()) {
      if (!identical(_callHandlers, handlers)) return;
      _deliver(handlers, _undelivered.remove(key)!);
    }
  }

  static const _actionKey = 'callAction';
  static const _accountIdKey = 'accountId';
  static const _roomIdKey = 'roomId';
  static const _callIdKey = 'callId';
  static const _open = 'open';
  static const _answer = 'answer';
  static const _decline = 'decline';

  /// Takes back the toasts of calls an earlier run left. The app must not
  /// wait for it.
  Future<void> start() async {
    for (final toast in await _toasts.delivered()) {
      final activation = _Activation.decode(toast.launch);
      if (activation == null) continue;
      // Still ringing, so shown again under the same ID.
      final wanted = _wanted[activation.callId];
      final shown = wanted != null && wanted.accountId == activation.accountId;
      if (!shown) await _toasts.cancel(toast.id);
    }
  }

  /// The toast of a ringing call plays the system's looping call sound,
  /// the one the user picked for calls in the sound settings.
  @override
  bool get ringsForCalls => true;

  @override
  Future<bool> showCall({
    required NotifiedCall call,
    required String title,
    required String body,
    required CallNotificationLabels labels,
    required bool ringsHere,
  }) async {
    _wanted[call.callId] = call;
    return _toasts.show(
      toastIdOf(call.accountId, call.callId),
      callToastXml(
        call: call,
        title: title,
        body: body,
        labels: labels,
        ringsHere: ringsHere,
      ),
    );
  }

  /// By the toast's tag, so also the toast of an earlier run that this one
  /// has not shown, as one whose button started the app.
  @override
  Future<void> closeCall(String callId) async {
    final accountId = _wanted.containsKey(callId)
        ? _wanted.remove(callId)?.accountId
        : _accountInFront();
    await _toasts.cancel(toastIdOf(accountId, callId));
  }

  /// Handles the activation of a toast with [payload] if it is a call's,
  /// and tells whether it was.
  bool handleActivation(String? payload) {
    final activation = _Activation.decode(payload);
    if (activation == null) return false;
    final handlers = _callHandlers;
    if (handlers != null) {
      _deliver(handlers, activation);
    } else {
      _undelivered[(
            accountId: activation.accountId,
            callId: activation.callId,
          )] =
          activation;
    }
    return true;
  }

  static void _deliver(
    CallNotificationHandlers handlers,
    _Activation activation,
  ) {
    final call = activation.call;
    switch (activation.action) {
      case _answer:
        handlers.onAnswered(call, null);
      case _decline:
        handlers.onDeclined(call);
      default:
        handlers.onOpened(call, null);
    }
  }

  /// The toast ID of [callId]'s toast for [accountId], the same in every
  /// run. Toasts of
  /// rooms take theirs from the same range by `String.hashCode`, which a
  /// call's ID, an event ID, does not run into but by chance.
  static int toastIdOf(String? accountId, String callId) {
    var hash = 0x811c9dc5;
    for (final unit in utf8.encode('call|${accountId ?? ''}|$callId')) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash & 0x7fffffff;
  }

  /// The toast of a call: one that [ringsHere] rings with the system's
  /// looping call sound until it is taken away, any other sounds once.
  static String callToastXml({
    required NotifiedCall call,
    required String title,
    required String body,
    required CallNotificationLabels labels,
    required bool ringsHere,
  }) {
    String payload(String action) => jsonEncode({
      _actionKey: action,
      _accountIdKey: call.accountId,
      _roomIdKey: call.roomId,
      _callIdKey: call.callId,
    });
    final audio = ringsHere
        ? '<audio src="ms-winsoundevent:Notification.Looping.Call" loop="true"/>'
        : '<audio src="ms-winsoundevent:Notification.Default" loop="false"/>';
    // Declining needs no window, so it does not bring the app forward.
    return '<toast scenario="incomingCall" useButtonStyle="true" '
        'launch="${_attribute(payload(_open))}">'
        '<visual><binding template="ToastGeneric">'
        '<text hint-callScenarioCenterAlign="true">${_text(title)}</text>'
        '<text hint-callScenarioCenterAlign="true">${_text(body)}</text>'
        '</binding></visual>'
        '<actions>'
        '<action content="${_attribute(labels.answer)}" '
        'arguments="${_attribute(payload(_answer))}" '
        'activationType="foreground" hint-buttonStyle="Success"/>'
        '<action content="${_attribute(labels.decline)}" '
        'arguments="${_attribute(payload(_decline))}" '
        'activationType="background" hint-buttonStyle="Critical"/>'
        '</actions>'
        '$audio'
        '</toast>';
  }

  static String _attribute(String value) =>
      const HtmlEscape(HtmlEscapeMode.attribute).convert(value);

  static String _text(String value) =>
      const HtmlEscape(HtmlEscapeMode.element).convert(value);
}

/// A click on a call's toast, as its payload names it.
class _Activation {
  const _Activation(this.action, this.call);

  final String action;
  final NotifiedCall call;

  String? get accountId => call.accountId;
  String get callId => call.callId;

  static _Activation? decode(String? payload) {
    if (payload == null || !payload.startsWith('{')) return null;
    try {
      final json = jsonDecode(payload);
      if (json is! JsonMap) return null;
      final action = json[WindowsCallNotifications._actionKey];
      final accountId = json[WindowsCallNotifications._accountIdKey];
      final roomId = json[WindowsCallNotifications._roomIdKey];
      final callId = json[WindowsCallNotifications._callIdKey];
      if (action is! String ||
          accountId is! String? ||
          roomId is! String ||
          callId is! String) {
        return null;
      }
      return _Activation(action, (
        accountId: accountId,
        roomId: roomId,
        callId: callId,
      ));
    } on FormatException {
      return null;
    }
  }
}

typedef _CallKey = ({String? accountId, String callId});
