import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';

/// Holds one listenable per watched user so a presence change only rebuilds
/// the widgets showing that user, not whole lists.
///
/// Values come from `HubEvents.presenceChanged`; the first [watch] of a user
/// also looks up what Rust already knows, batched with other first watches.
/// Only users someone listens to are kept: Rust caches what was looked up,
/// so watching a user again is answered from there.
class PresenceStore {
  PresenceStore._();

  @visibleForTesting
  PresenceStore.forTesting();

  static final PresenceStore instance = PresenceStore._();

  final Map<String, Set<_PresenceWatcher>> _watched = {};
  final Set<String> _queuedLookups = {};
  final Set<String> _fetchesInFlight = {};
  StreamSubscription<List<UserPresence>>? _changes;

  void start() {
    _changes ??= HubEvents.presenceChanged.listen(apply);
  }

  /// Registers with the store once listened to; until then it only holds
  /// what is known when it was made.
  ValueListenable<UserPresence> watch(String userId) =>
      _watched[userId]?.firstOrNull ?? _PresenceWatcher(this, userId);

  @visibleForTesting
  Iterable<String> get watchedUserIds => _watched.keys;

  /// Fetches a fresh value from the server when sync has not provided one,
  /// for views that show the last-seen time.
  Future<void> refresh(String userId) async {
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
      for (final watcher in [...?_watched[presence.userId]]) {
        watcher.value = presence;
      }
    }
  }

  /// Forgets every user's presence, e.g. after logging out. Views still on
  /// screen show the presence as unknown until they watch again.
  void clear() {
    final watchers = _watched.values.expand((watchers) => watchers).toList();
    _watched.clear();
    _queuedLookups.clear();
    _fetchesInFlight.clear();
    for (final watcher in watchers) {
      watcher.value = UserPresence.unknown(watcher.userId);
    }
  }

  /// Looks up every watched user again once a new session is running.
  void reload() {
    _watched.keys.forEach(_queueLookup);
  }

  void _register(_PresenceWatcher watcher) {
    final watchers = _watched.putIfAbsent(watcher.userId, () => {});
    final known = watchers.firstOrNull;
    watchers.add(watcher);
    if (known == null) {
      _queueLookup(watcher.userId);
    } else {
      watcher.value = known.value;
    }
  }

  void _unregister(_PresenceWatcher watcher) {
    final watchers = _watched[watcher.userId];
    if (watchers == null || !watchers.remove(watcher)) {
      return;
    }
    if (watchers.isEmpty) {
      _watched.remove(watcher.userId);
    }
  }

  void _queueLookup(String userId) {
    final isFirstInBatch = _queuedLookups.isEmpty;
    _queuedLookups.add(userId);
    if (isFirstInBatch) {
      scheduleMicrotask(_lookUpQueued);
    }
  }

  Future<void> _lookUpQueued() async {
    final userIds = _queuedLookups.where(_watched.containsKey).toList();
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
          .where(
            (presence) =>
                _watched[presence.userId]?.firstOrNull?.value.isKnown == false,
          )
          .toList(),
    );
  }
}

/// One user's presence, registered with its store while it has listeners.
class _PresenceWatcher extends ValueNotifier<UserPresence> {
  _PresenceWatcher(this._store, this.userId)
    : super(UserPresence.unknown(userId));

  final PresenceStore _store;
  final String userId;

  /// Unlike [hasListeners], already lower while a listener that removed
  /// itself during a notification is still being notified.
  int _listeners = 0;

  @override
  void addListener(VoidCallback listener) {
    if (_listeners++ == 0) {
      _store._register(this);
    }
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (_listeners > 0 && --_listeners == 0) {
      _store._unregister(this);
    }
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
