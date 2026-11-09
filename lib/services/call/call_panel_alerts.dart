// Keeps the macOS panel of a ringing call for the app as a whole: the panel
// tells of a call of any account that runs, the one in front and those in
// the background alike, and stays with a call across a switch between them.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart' show ColorScheme;
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart' show avatarInitial;

import 'call_alerts.dart';
import 'call_center.dart';
import 'call_notifications.dart';
import 'call_panel.dart';

/// The calls ringing for each account that runs, which on the desktop is
/// every signed-in one.
abstract interface class AccountsRinging implements Listenable {
  /// By account, for the accounts whose calls are known.
  Map<String, List<IncomingCall>> get ringing;

  /// Where [accountId]'s calls are looked up.
  CallDirectory directory(String accountId);

  void dispose();
}

/// The ringing of the signed-in [accounts] as Rust tells it.
class HubAccountsRinging extends ChangeNotifier implements AccountsRinging {
  HubAccountsRinging(this._accounts) {
    _accounts.addListener(_follow);
    _follow();
  }

  final ValueListenable<List<AccountSummary>> _accounts;
  final Map<String, StreamSubscription<List<IncomingCall>>> _updates = {};
  final Map<String, List<IncomingCall>> _ringing = {};
  var _disposed = false;

  @override
  Map<String, List<IncomingCall>> get ringing => Map.unmodifiable(_ringing);

  @override
  CallDirectory directory(String accountId) =>
      HubCallDirectory(AccountHub(accountId));

  void _follow() {
    final running = {
      for (final account in _accounts.value)
        if (!account.needsSignIn) account.id,
    };
    final gone = _updates.keys.where((id) => !running.contains(id)).toList();
    for (final accountId in gone) {
      unawaited(_updates.remove(accountId)?.cancel());
      _ringing.remove(accountId);
    }
    for (final accountId in running) {
      if (!_updates.containsKey(accountId)) unawaited(_start(accountId));
    }
    if (gone.isNotEmpty) notifyListeners();
  }

  Future<void> _start(String accountId) async {
    final hub = AccountHub(accountId);
    final updates = hub.events.incomingCalls.listen(
      (calls) => _set(accountId, calls),
    );
    _updates[accountId] = updates;
    // What arrives while the list loads is newer than it.
    updates.pause();
    try {
      final calls = await hub.incomingCalls();
      if (identical(_updates[accountId], updates)) _set(accountId, calls);
    } on HubException {
      // The next change brings the whole list.
    } finally {
      updates.resume();
    }
  }

  void _set(String accountId, List<IncomingCall> calls) {
    if (_disposed) return;
    _ringing[accountId] = calls;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _accounts.removeListener(_follow);
    for (final updates in _updates.values) {
      unawaited(updates.cancel());
    }
    _updates.clear();
    super.dispose();
  }
}

/// Shows the panel for one ringing call at a time, of whichever account,
/// unless the app's window shows that very call.
class CallPanelAlerts {
  /// [shownInApp] is the call the app's window shows while it is in front,
  /// `null` while it shows none; [handlers] what the panel's buttons do.
  CallPanelAlerts({
    required this._panel,
    required this._accounts,
    required this._localizations,
    required this._colors,
    required this._shownInApp,
    required CallNotificationHandlers handlers,
  }) {
    _panel.callHandlers = handlers;
    _accounts.addListener(reconsider);
    reconsider();
  }

  final CallPanel _panel;
  final AccountsRinging _accounts;
  final AppLocalizations Function() _localizations;
  final ColorScheme Function() _colors;
  final NotifiedCall? Function() _shownInApp;

  /// The account in front. Its call center leaves out the call this device
  /// is in, which Rust's list of the account's ringing calls keeps.
  CallCenter? get center => _center;
  CallCenter? _center;
  set center(CallCenter? center) {
    if (identical(center, _center)) return;
    _center?.removeListener(reconsider);
    _center = center?..addListener(reconsider);
    reconsider();
  }

  /// Who calls on each call ringing, looked up once each time it starts to
  /// ring; one that stopped and rings again is a new round.
  final Map<NotifiedCall, _Round> _rounds = {};

  /// The call the panel is for, which it stays with while that rings.
  NotifiedCall? _chosen;

  /// What the panel shows now, `null` while it is not up.
  CallPanelContent? _shown;
  var _disposed = false;

  /// Called whenever the calls, the app's window, its theme or its language
  /// change.
  void reconsider() {
    if (_disposed) return;
    final ringing = _ringing();
    _rounds.removeWhere((call, _) => !ringing.containsKey(call));
    final shownInApp = _shownInApp();
    final candidates = ringing.keys.where((call) => call != shownInApp);
    final chosen = candidates.contains(_chosen)
        ? _chosen
        : candidates.firstOrNull;
    _chosen = chosen;
    if (chosen == null) {
      _close();
      return;
    }
    final round = _rounds[chosen] ??= _startRound(chosen, ringing[chosen]!);
    final caller = round.caller;
    if (caller == null) {
      _close();
      return;
    }
    final l10n = _localizations();
    final content = CallPanelContent(
      call: chosen,
      title: caller.name,
      subtitle: incomingCallSubtitle(l10n, caller.room),
      initial: avatarInitial(caller.name),
      avatar: round.avatar,
      answer: l10n.callAnswer,
      decline: l10n.callDecline,
      colors: _colors(),
    );
    if (content == _shown) return;
    _shown = content;
    unawaited(_panel.show(content));
  }

  /// Every call ringing, those of the account in front first.
  Map<NotifiedCall, ({IncomingCall call, CallDirectory directory})> _ringing() {
    final center = _center;
    final front = center != null && center.ringingKnown ? center : null;
    return {
      if (front != null)
        for (final call in front.ringing)
          (
            accountId: front.accountId,
            roomId: call.roomId,
            callId: call.eventId,
          ): (
            call: call,
            directory: front.directory,
          ),
      for (final MapEntry(key: accountId, value: calls)
          in _accounts.ringing.entries)
        if (accountId != front?.accountId)
          for (final call in calls)
            (accountId: accountId, roomId: call.roomId, callId: call.eventId): (
              call: call,
              directory: _accounts.directory(accountId),
            ),
    };
  }

  static const _avatarSize = 96;

  _Round _startRound(
    NotifiedCall key,
    ({IncomingCall call, CallDirectory directory}) ringing,
  ) {
    final round = _Round();
    unawaited(_lookUp(key, round, ringing.call, ringing.directory));
    return round;
  }

  /// Whether [round] is still the one of [key]: the call may have stopped
  /// ringing, and rung again, while it was looked up.
  bool _current(NotifiedCall key, _Round round) =>
      !_disposed && identical(_rounds[key], round);

  Future<void> _lookUp(
    NotifiedCall key,
    _Round round,
    IncomingCall call,
    CallDirectory directory,
  ) async {
    final caller = await describeCaller(directory, call);
    if (!_current(key, round)) return;
    round.caller = caller;
    reconsider();
    final avatarUrl = caller.avatarUrl;
    if (avatarUrl == null) return;
    Uint8List? avatar;
    try {
      avatar = await directory.avatar(call.roomId, avatarUrl, _avatarSize);
    } on HubException {
      // The initial stands in for the picture.
    }
    if (avatar == null || !_current(key, round)) return;
    round.avatar = avatar;
    reconsider();
  }

  void _close() {
    if (_shown == null) return;
    _shown = null;
    unawaited(_panel.close());
  }

  void dispose() {
    _close();
    _disposed = true;
    _accounts.removeListener(reconsider);
    _center?.removeListener(reconsider);
    _panel.callHandlers = null;
  }
}

/// One stretch of a call's ringing, with who calls once looked up.
class _Round {
  CallerDescription? caller;
  Uint8List? avatar;
}
