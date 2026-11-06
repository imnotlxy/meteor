import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/notification_target.dart';

/// Opens the target of a tapped notification, whichever way the tap arrived:
/// a local notification from [NotificationCoordinator] or a push shown by the
/// platform push SDK through [PushManager].
///
/// A tap that arrives while the session present at launch is still being
/// restored is held until that session is authenticated. Once the launch
/// session is gone (it failed to restore or signed out), held and later
/// unauthenticated taps are dropped, so a notification is never opened in an
/// account it does not belong to.
///
/// A notification of another signed-in account first switches to that
/// account, and opens once it is running.
class NotificationTapRouter {
  NotificationTapRouter({
    Future<String?> Function()? runningAccountId,
    Future<void> Function(String accountId)? switchToAccount,
  }) : _runningAccountId = runningAccountId ?? (() async => null),
       _switchToAccount = switchToAccount ?? ((_) async {});

  /// The account that runs now, as far as it is known.
  final Future<String?> Function() _runningAccountId;
  final Future<void> Function(String accountId) _switchToAccount;

  void Function(NotificationTarget target)? onOpen;

  bool _authenticated = false;
  bool _launchSessionCurrent = true;
  NotificationTarget? _held;

  /// Waits for the account it was switched to, past the session ending.
  NotificationTarget? _awaitingSwitch;

  void open(NotificationTarget target) {
    if (_authenticated) {
      _openInItsAccount(target);
    } else if (_launchSessionCurrent) {
      _held = target;
    }
  }

  /// Opens the tap that launched the app. Reading it from the platform can
  /// take long enough for the launch session to end and another account to
  /// sign in, so it is dropped unless the launch session is still current.
  void openLaunchTap(NotificationTarget target) {
    if (_launchSessionCurrent) {
      open(target);
    }
  }

  void setAuthenticated(bool authenticated) {
    _authenticated = authenticated;
    if (!authenticated) {
      _launchSessionCurrent = false;
      _held = null;
      return;
    }
    final switched = _awaitingSwitch;
    _awaitingSwitch = null;
    if (switched != null) {
      _openIfRunning(switched);
      return;
    }
    final held = _held;
    _held = null;
    if (held != null) {
      _openInItsAccount(held);
    }
  }

  Future<void> _openInItsAccount(NotificationTarget target) async {
    final accountId = target.accountId;
    final runningId = accountId == null ? null : await _runningAccountId();
    if (!_authenticated) {
      return;
    }
    if (accountId == null || runningId == null || runningId == accountId) {
      onOpen?.call(target);
      return;
    }
    _awaitingSwitch = target;
    try {
      await _switchToAccount(accountId);
    } on HubException {
      // Its session could not start, and the running account carries on.
      if (identical(_awaitingSwitch, target)) {
        _awaitingSwitch = null;
      }
    }
  }

  /// A switch that failed brings the previous account back, in which the
  /// target must not open, nor switch again.
  Future<void> _openIfRunning(NotificationTarget target) async {
    final runningId = await _runningAccountId();
    if (_authenticated && runningId == target.accountId) {
      onOpen?.call(target);
    }
  }
}
