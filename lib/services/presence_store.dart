import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';

/// Holds one listenable per user so a presence change only rebuilds the
/// widgets showing that user, not whole lists.
///
/// Values come from `HubEvents.presenceChanged`; the first [watch] of a user
/// also looks up what Rust already knows, batched with other first watches.
class PresenceStore {
  PresenceStore._();

  static final PresenceStore instance = PresenceStore._();

  final Map<String, ValueNotifier<UserPresence>> _presences = {};
  final Set<String> _queuedLookups = {};
  final Set<String> _fetchesInFlight = {};
  StreamSubscription<List<UserPresence>>? _changes;

  void start() {
    _changes ??= HubEvents.presenceChanged.listen(apply);
  }

  ValueListenable<UserPresence> watch(String userId) {
    final existing = _presences[userId];
    if (existing != null) {
      return existing;
    }
    final notifier = ValueNotifier(UserPresence.unknown(userId));
    _presences[userId] = notifier;
    _queueLookup(userId);
    return notifier;
  }

  /// Fetches a fresh value from the server when sync has not provided one,
  /// for views that show the last-seen time.
  Future<void> refresh(String userId) async {
    watch(userId);
    if (!_fetchesInFlight.add(userId)) {
      return;
    }
    final session = AccountSession.current;
    try {
      final presence = await Hub.userPresence(userId);
      if (session.isCurrent) {
        apply([presence]);
      }
    } on HubException {
      // Presence is decoration; the view keeps showing what it has.
    } finally {
      if (session.isCurrent) {
        _fetchesInFlight.remove(userId);
      }
    }
  }

  @visibleForTesting
  void apply(List<UserPresence> presences) {
    for (final presence in presences) {
      final notifier = _presences[presence.userId];
      if (notifier == null) {
        _presences[presence.userId] = ValueNotifier(presence);
      } else {
        notifier.value = presence;
      }
    }
  }

  /// Forgets every user's presence, e.g. after logging out.
  void clear() {
    for (final notifier in _presences.values) {
      notifier.value = UserPresence.unknown(notifier.value.userId);
    }
    _fetchesInFlight.clear();
  }

  /// Looks up every watched user again once a new session is running.
  void reload() {
    _presences.keys.forEach(_queueLookup);
  }

  void _queueLookup(String userId) {
    final isFirstInBatch = _queuedLookups.isEmpty;
    _queuedLookups.add(userId);
    if (isFirstInBatch) {
      scheduleMicrotask(_lookUpQueued);
    }
  }

  Future<void> _lookUpQueued() async {
    final userIds = _queuedLookups.toList();
    _queuedLookups.clear();
    if (userIds.isEmpty) {
      return;
    }
    final session = AccountSession.current;
    final List<UserPresence> presences;
    try {
      presences = await Hub.userPresences(userIds);
    } on HubException {
      return;
    }
    if (!session.isCurrent) {
      return;
    }
    // A sync event may have delivered fresher data while this was pending.
    apply(
      presences
          .where((presence) => !_presences[presence.userId]!.value.isKnown)
          .toList(),
    );
  }
}

/// Ticks once a minute while something listens, so relative "last seen"
/// labels stay current without per-frame work or one timer per widget.
class PresenceClock extends ChangeNotifier
    implements ValueListenable<DateTime> {
  PresenceClock._();

  static final PresenceClock instance = PresenceClock._();

  static const _interval = Duration(minutes: 1);

  Timer? _timer;

  /// Counted rather than read from [hasListeners], which stays up while a
  /// listener that removed itself during a notification is notified. Counts
  /// are per callback because removing one that is not registered is a no-op.
  final Map<VoidCallback, int> _registrations = {};

  @override
  DateTime get value => DateTime.now();

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    _registrations.update(listener, (count) => count + 1, ifAbsent: () => 1);
    _timer ??= Timer.periodic(_interval, (_) => notifyListeners());
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    final count = _registrations[listener];
    if (count == null) return;
    if (count > 1) {
      _registrations[listener] = count - 1;
      return;
    }
    _registrations.remove(listener);
    if (_registrations.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }
}
