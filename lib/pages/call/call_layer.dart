// What of calls stays over every page: a ringing call, as a page of its own
// on phones and a dialog in larger windows, and the bar back to the call
// this device is in on pages that keep no place for it. Sits above the
// navigator, so that it shows whichever page is open. It also keeps the
// alerts of ringing calls outside the app going, whose buttons answer and
// decline as the app's do, and on macOS the panel of a ringing call of any
// account.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/accounts.dart' as accounts;
import 'package:meteor/services/call/call_alerts.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/call/call_panel_alerts.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import 'call_mini_bar.dart';
import 'call_page.dart';
import 'call_scope.dart';
import 'incoming_call.dart';

class CallLayer extends StatefulWidget {
  const CallLayer({
    super.key,
    required this.center,
    required this.navigatorKey,
    this.pageDepth,
    this.alertOutlets,
    this.openInAccount,
    this.declineInAccount = _declineInAccount,
    this.switchToAccount = accounts.switchToAccount,
    this.accountsRinging = _hubAccountsRinging,
    required this.child,
  });

  /// `null` while nobody is signed in.
  final CallCenter? center;
  final GlobalKey<NavigatorState> navigatorKey;

  /// How many pages the navigator has open. The first page, the room list,
  /// keeps a place for the call bar itself; over other pages the layer shows
  /// the bar at the bottom. Without it, the layer always does.
  final ValueListenable<int>? pageDepth;

  /// Where ringing calls are told of outside the app; `null` for nowhere.
  final CallAlertOutlets? alertOutlets;

  /// Opens a room of another account, switching to it, as the notification
  /// of a message there does.
  final void Function(NotificationTarget target)? openInAccount;

  /// Declines a call of another account, which keeps running in the
  /// background on the desktop, without bringing that account in front.
  final Future<void> Function(NotifiedCall call) declineInAccount;

  /// Brings another account in front, as the account switcher does, for
  /// answering a call of that account there.
  final Future<void> Function(String accountId) switchToAccount;

  /// Follows the calls ringing for every signed-in account, which the panel
  /// of [alertOutlets] tells of.
  final AccountsRinging Function() accountsRinging;

  final Widget child;

  static Future<void> _declineInAccount(NotifiedCall call) =>
      AccountHub(call.accountId).declineCall(call.roomId, call.callId);

  static AccountsRinging _hubAccountsRinging() =>
      HubAccountsRinging(accounts.AccountsStore.instance);

  @override
  State<CallLayer> createState() => _CallLayerState();
}

class _CallLayerState extends State<CallLayer> {
  final _placement = CallScreenPlacement();
  StreamSubscription<void>? _screenRequests;
  CallAlerts? _alerts;
  CallPanelAlerts? _panelAlerts;
  AccountsRinging? _accountsRinging;

  /// The call of another account answered from its notification, which the
  /// next account in front answers if it is that one.
  NotifiedCall? _answerAfterSwitch;
  AppSettingsController? _settings;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _followScreenRequests();
    _lifecycle = AppLifecycleListener(
      onStateChange: (_) => _reconsiderAlerts(),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final settings = AppSettingsScope.maybeRead(context);
    if (!identical(settings, _settings)) {
      _settings?.removeListener(_reconsiderAlerts);
      _settings = settings?..addListener(_reconsiderAlerts);
    }
    _alerts ??= _makeAlerts();
    // Also when the theme or the language changes, which the panel follows.
    if (_panelAlerts == null) {
      _panelAlerts = _makePanelAlerts();
    } else {
      _panelAlerts?.reconsider();
    }
  }

  @override
  void didUpdateWidget(CallLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.center != widget.center) _followScreenRequests();
    if (!identical(oldWidget.center, widget.center) ||
        !identical(oldWidget.alertOutlets, widget.alertOutlets)) {
      _alerts?.dispose();
      _alerts = _makeAlerts();
    }
    if (!identical(oldWidget.alertOutlets, widget.alertOutlets)) {
      _disposePanelAlerts();
      _panelAlerts = _makePanelAlerts();
    } else {
      // Its calls ring on in the background, where the panel follows them.
      _panelAlerts?.center = widget.center;
    }
  }

  @override
  void dispose() {
    unawaited(_screenRequests?.cancel());
    _alerts?.dispose();
    _disposePanelAlerts();
    _settings?.removeListener(_reconsiderAlerts);
    _lifecycle.dispose();
    super.dispose();
  }

  void _followScreenRequests() {
    unawaited(_screenRequests?.cancel());
    _screenRequests = widget.center?.screenRequests.listen(
      (_) => WidgetsBinding.instance.addPostFrameCallback(
        (_) => _showCallScreen(),
      ),
    );
  }

  CallAlerts? _makeAlerts() {
    final center = widget.center;
    final outlets = widget.alertOutlets;
    if (center == null || outlets == null) return null;
    // Whichever account comes in front next, the answer was for the switch
    // that has just ended, and not for one the user makes later. Taken
    // before the alerts start, which may hand over a press that was waiting
    // for them and asks for another switch.
    final answer = _answerAfterSwitch;
    _answerAfterSwitch = null;
    final alerts = CallAlerts(
      center: center,
      outlets: outlets,
      localizations: () => context.l10n,
      mayNotify: _mayNotify,
      onAnswer: (call) => unawaited(_answer(call)),
      onDecline: (call) => unawaited(_declineQuietly(center, call)),
      elsewhere: _elsewhere,
    );
    if (answer != null && answer.accountId == center.accountId) {
      // Answering shows the call's page, which cannot happen while building.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(_alerts, alerts)) alerts.answerOnceRinging(answer.callId);
      });
    }
    return alerts;
  }

  /// What is done with a call of an account not in front.
  late final _elsewhere = CallNotificationHandlers(
    onOpened: _openElsewhere,
    onAnswered: (call, token) {
      unawaited(widget.alertOutlets?.attention.present(token));
      unawaited(_answerElsewhere(call));
    },
    onDeclined: (call) => unawaited(_declineElsewhere(call)),
  );

  /// The panel's buttons do what a notification's do, also while no
  /// account is in front to take a call of its own, as during a switch.
  late final _panelHandlers = CallNotificationHandlers(
    onOpened: (call, token) =>
        (_alerts?.handlers ?? _elsewhere).onOpened(call, token),
    onAnswered: (call, token) =>
        (_alerts?.handlers ?? _elsewhere).onAnswered(call, token),
    onDeclined: (call) => (_alerts?.handlers ?? _elsewhere).onDeclined(call),
  );

  CallPanelAlerts? _makePanelAlerts() {
    final panel = widget.alertOutlets?.panel;
    if (panel == null) return null;
    final ringing = _accountsRinging = widget.accountsRinging();
    return CallPanelAlerts(
      panel: panel,
      accounts: ringing,
      localizations: () => context.l10n,
      colors: () => Theme.of(context).colorScheme,
      shownInApp: _callShownInApp,
      handlers: _panelHandlers,
    )..center = widget.center;
  }

  void _disposePanelAlerts() {
    _panelAlerts?.dispose();
    _panelAlerts = null;
    _accountsRinging?.dispose();
    _accountsRinging = null;
  }

  /// The layer shows the first call ringing for the account in front over
  /// whatever page is open, so whenever the window is in front.
  NotifiedCall? _callShownInApp() {
    final center = widget.center;
    final call = center?.ringing.firstOrNull;
    if (center == null || call == null || !_inFront()) return null;
    return (
      accountId: center.accountId,
      roomId: call.roomId,
      callId: call.eventId,
    );
  }

  void _openElsewhere(NotifiedCall call, String? activationToken) {
    unawaited(widget.alertOutlets?.attention.present(activationToken));
    widget.openInAccount?.call(
      NotificationTarget(roomId: call.roomId, accountId: call.accountId),
    );
  }

  /// Answers as answering in the app does, showing the call's page without
  /// opening its room: opening the room once the account is in front would
  /// close that page, as it closes whatever is open over the room before.
  Future<void> _answerElsewhere(NotifiedCall call) async {
    final accountId = call.accountId;
    if (accountId == null) return;
    _answerAfterSwitch = call;
    try {
      await widget.switchToAccount(accountId);
    } on HubException {
      // Its session could not start, and the running account carries on
      // without a switch to take the answer.
      if (identical(_answerAfterSwitch, call)) _answerAfterSwitch = null;
    }
  }

  /// Nothing in front shows the call, so a failure has nowhere to be told.
  Future<void> _declineElsewhere(NotifiedCall call) async {
    try {
      await widget.declineInAccount(call);
    } on Exception {
      return;
    }
  }

  void _reconsiderAlerts() {
    _alerts?.reconsider();
    _panelAlerts?.reconsider();
  }

  /// As for messages: the user's switch for notifications, and whether they
  /// want them while the app is in front.
  bool _mayNotify() {
    final settings = _settings;
    if (settings == null) return true;
    return settings.notificationsEnabled &&
        (!_inFront() || settings.notifyWhenAppInForeground);
  }

  /// On macOS, the app is resumed while it is active with its window on
  /// screen, which makes its only window the key one.
  static bool _inFront() =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  void _showCallScreen() {
    final center = widget.center;
    final navigator = _placement.navigator ?? widget.navigatorKey.currentState;
    if (center == null ||
        navigator == null ||
        center.active == null ||
        center.screenShown) {
      return;
    }
    center.screenShown = true;
    unawaited(navigator.push(CallPage.route()));
  }

  Future<void> _answer(IncomingCall call) async {
    final center = widget.center;
    if (center == null) return;
    final answering = center.answer(call);
    _showCallScreen();
    await answering;
  }

  @override
  Widget build(BuildContext context) {
    final center = widget.center;
    if (center == null) return widget.child;
    return ListenableBuilder(
      listenable: Listenable.merge([center, ?widget.pageDepth]),
      builder: (context, child) {
        final ringing = center.ringing.firstOrNull;
        final active = center.active;
        final platform = Theme.of(context).platform;
        final pageDepth = widget.pageDepth?.value;
        final showsBar =
            active != null &&
            !center.screenShown &&
            (pageDepth == null || pageDepth > 1) &&
            MediaQuery.viewInsetsOf(context).bottom == 0;
        return CallScope(
          center: center,
          showCallScreen: _showCallScreen,
          placement: _placement,
          offersCalls: center.enabled,
          child: CallbackShortcuts(
            bindings: {
              if (ringing != null) ...{
                primaryShortcut(
                  LogicalKeyboardKey.keyA,
                  platform,
                  shift: true,
                ): () =>
                    unawaited(_answer(ringing)),
                primaryShortcut(
                  LogicalKeyboardKey.keyD,
                  platform,
                  shift: true,
                ): () =>
                    unawaited(_declineQuietly(center, ringing)),
              },
            },
            child: Stack(
              children: [
                _CallBarDock(
                  bar: showsBar
                      ? CallMiniBar(
                          call: active,
                          center: center,
                          onOpen: _showCallScreen,
                          tooltips: false,
                        )
                      : null,
                  child: child!,
                ),
                Positioned.fill(
                  child: IncomingCallPresence(
                    call: ringing,
                    directory: center.directory,
                    fullPage:
                        MediaQuery.widthOf(context) < kMediumWidthBreakpoint,
                    onAnswer: (call) => unawaited(_answer(call)),
                    onDecline: center.decline,
                  ),
                ),
              ],
            ),
          ),
        );
      },
      child: widget.child,
    );
  }

  /// A shortcut or a notification has no button of its own to show a
  /// failure on; the call it stands for keeps ringing, which tells the user.
  Future<void> _declineQuietly(CallCenter center, IncomingCall call) async {
    try {
      await center.decline(call);
    } on Exception {
      return;
    }
  }
}

/// [child] with [bar] under it, which opens and closes over the bottom of
/// [child] instead of pushing it up at once. While the bar is there, it
/// keeps clear of the system's bottom insets in place of [child], also while
/// it closes, so that what sits at the bottom of [child] moves only with the
/// bar.
class _CallBarDock extends StatefulWidget {
  const _CallBarDock({required this.bar, required this.child});

  /// `null` while there is no bar.
  final Widget? bar;
  final Widget child;

  @override
  State<_CallBarDock> createState() => _CallBarDockState();
}

class _CallBarDockState extends State<_CallBarDock> {
  var _closing = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) _closing = false;
  }

  @override
  void didUpdateWidget(_CallBarDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.bar != null) {
      _closing = false;
    } else if (oldWidget.bar != null) {
      _closing = !Motion.of(context).isReduced;
    }
  }

  @override
  Widget build(BuildContext context) {
    final bar = widget.bar;
    final docked = bar != null || _closing;
    return Column(
      children: [
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeBottom: docked,
            child: widget.child,
          ),
        ),
        // There while no bar is either, so that one that comes opens.
        ColoredBox(
          color: Theme.of(context).colorScheme.surface,
          child: SafeArea(
            top: false,
            bottom: docked,
            child: MotionReveal(
              onClosed: () => setState(() => _closing = false),
              child: bar == null
                  ? null
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                      child: bar,
                    ),
            ),
          ),
        ),
      ],
    );
  }
}
