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

  /// Shows the notification of a call ringing, under [callId], which the
  /// [callHandlers] are given back. [ringsHere] is for a call the app rings
  /// for itself, which the desktop is not to add a sound to.
  Future<void> showCall({
    required String callId,
    required String title,
    required String body,
    required CallNotificationLabels labels,
    required bool ringsHere,
  });

  /// Takes the notification of the call away, at once as far as clicks go.
  Future<void> closeCall(String callId);
}

/// What the user does with the notification of a ringing call, each given
/// the call's ID and, for what brings the app forward, the activation token
/// a server may hand along.
class CallNotificationHandlers {
  const CallNotificationHandlers({
    required this.onOpened,
    required this.onAnswered,
    required this.onDeclined,
  });

  final void Function(String callId, String? activationToken) onOpened;
  final void Function(String callId, String? activationToken) onAnswered;
  final void Function(String callId) onDeclined;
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
