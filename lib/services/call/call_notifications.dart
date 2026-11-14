// The notifications of ringing calls, as each desktop shows them: what
// `CallAlerts` asks of them and what the user does with them.

/// The notifications of ringing calls on the desktop, one per call.
///
/// Like the rest of desktop integration, they are a convenience: nothing
/// here throws when they cannot be shown, and the app's own incoming call
/// view is what the user can rely on.
abstract interface class CallNotifications {
  /// What the user does with them; set by whoever shows them, as calls come
  /// and go with the account in front.
  CallNotificationHandlers? callHandlers;

  /// Whether the desktop rings with the system's own call sound for as long
  /// as the notification of a call that [showCall] was told [ringsHere] is
  /// up, so the app does not ring as well.
  bool get ringsForCalls;

  /// Shows the notification of [call] ringing, which the [callHandlers] are
  /// given back. [ringsHere] is for a call that rings on this device: unless
  /// the desktop [ringsForCalls], the app rings for it itself, and the
  /// desktop is not to add a sound to it.
  ///
  /// Completes with whether the desktop took the notification; one it
  /// refused, or that could not reach it, does not ring.
  Future<bool> showCall({
    required NotifiedCall call,
    required String title,
    required String body,
    required CallNotificationLabels labels,
    required bool ringsHere,
  });

  /// Takes the notification of the call away, at once as far as clicks go.
  Future<void> closeCall(String callId);
}

/// A ringing call as its notification names it, which outlives a switch of
/// accounts and, on some desktops, the app itself.
typedef NotifiedCall = ({String? accountId, String roomId, String callId});

/// What the user does with the notification of a ringing call, each given
/// the call and, for what brings the app forward, the activation token a
/// server may hand along. The call may be another account's than the one
/// in front.
class CallNotificationHandlers {
  const CallNotificationHandlers({
    required this.onOpened,
    required this.onAnswered,
    required this.onDeclined,
  });

  final void Function(NotifiedCall call, String? activationToken) onOpened;
  final void Function(NotifiedCall call, String? activationToken) onAnswered;
  final void Function(NotifiedCall call) onDeclined;
}

/// The words on the notification of a call.
class CallNotificationLabels {
  const CallNotificationLabels({
    required this.open,
    required this.answer,
    required this.decline,
  });

  final String open;
  final String answer;
  final String decline;
}
