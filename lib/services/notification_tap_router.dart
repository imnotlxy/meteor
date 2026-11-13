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
/// account, and opens once it is running. While accounts switch, whoever
/// started it, only the latest tap is kept, and it is routed by its own
/// account once the switch is over. One switch runs at a time.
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

  /// What a switch this router asked for was meant to open. Kept past the
  /// session ending, as switching ends the session it leaves.
  NotificationTarget? _awaitingSwitch;
  bool _switchCallRunning = false;

  /// Between `account_switching` and the next account's session, however the
  /// switch was started.
  bool _sessionSwitching = false;

  /// The latest tap that came while accounts switched.
  NotificationTarget? _tappedDuringSwitch;

  bool get _switching => _awaitingSwitch != null || _sessionSwitching;

  void open(NotificationTarget target) {
    if (_switching) {
      _tappedDuringSwitch = target;
    } else if (_authenticated) {
      _route(target);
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

  /// The running account is ending for another one to start, which
  /// [setAuthenticated] tells of once it runs.
  void accountSwitching() {
    _sessionSwitching = true;
  }

  /// No account runs any longer, and none is on its way: the sign-out or the
  /// failed restore ends whatever switch was going on, with its taps.
  void sessionEnded() {
    _sessionSwitching = false;
    _awaitingSwitch = null;
    _tappedDuringSwitch = null;
    setAuthenticated(false);
  }

  void setAuthenticated(bool authenticated) {
    _authenticated = authenticated;
    if (!authenticated) {
      _launchSessionCurrent = false;
      _held = null;
      return;
    }
    _sessionSwitching = false;
    if (_switchCallRunning) {
      // The switch's own outcome settles it.
      return;
    }
    _settleSwitch();
  }

  /// Routes what was tapped last during the switch, or else what the switch
  /// was for. Neither switches back to the account the switch just failed to
  /// bring in front.
  void _settleSwitch() {
    final switchedFor = _awaitingSwitch;
    final target = _tappedDuringSwitch ?? switchedFor;
    _awaitingSwitch = null;
    _tappedDuringSwitch = null;
    if (target != null) {
      _route(target, notSwitchingTo: switchedFor?.accountId);
      return;
    }
    final held = _held;
    _held = null;
    if (held != null) {
      _route(held);
    }
  }

  Future<void> _route(
    NotificationTarget target, {
    String? notSwitchingTo,
  }) async {
    final accountId = target.accountId;
    final runningId = accountId == null ? null : await _runningAccountId();
    if (_switching) {
      _tappedDuringSwitch ??= target;
      return;
    }
    if (!_authenticated) {
      return;
    }
    if (accountId == null || runningId == null || runningId == accountId) {
      onOpen?.call(target);
    } else if (accountId != notSwitchingTo) {
      await _switchTo(target, accountId);
    }
  }

  Future<void> _switchTo(NotificationTarget target, String accountId) async {
    _awaitingSwitch = target;
    _switchCallRunning = true;
    var refused = false;
    try {
      await _switchToAccount(accountId);
    } on HubException {
      // Its session could not start, and the running account carries on.
      refused = true;
    }
    _switchCallRunning = false;
    final runningId = refused ? null : await _runningAccountId();
    if (!identical(_awaitingSwitch, target) ||
        _sessionSwitching ||
        !_authenticated) {
      // The session ended, or the next one settles the switch once it runs.
      return;
    }
    if (refused || runningId == accountId) {
      _settleSwitch();
    }
  }
}
