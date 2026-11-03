import 'package:flutter/foundation.dart';

/// Listeners registered per key, for repositories whose entries (an image,
/// an audio file, a transcription) change independently of each other, so a
/// change rebuilds only what shows that entry.
class KeyedListeners {
  /// Called once a key loses its last listener, e.g. so a cache may evict
  /// what is no longer on screen.
  final void Function(String key)? onUnwatched;

  KeyedListeners({this.onUnwatched});

  final Map<String, Set<VoidCallback>> _byKey = <String, Set<VoidCallback>>{};
  final Set<void Function(String key)> _everyKey = <void Function(String)>{};

  bool isWatched(String key) => _byKey.containsKey(key);

  KeyedSubscription watch(String key, VoidCallback listener) {
    (_byKey[key] ??= <VoidCallback>{}).add(listener);
    return KeyedSubscription(() {
      final listeners = _byKey[key];
      if (listeners == null || !listeners.remove(listener)) {
        return;
      }
      if (listeners.isEmpty) {
        _byKey.remove(key);
        onUnwatched?.call(key);
      }
    });
  }

  /// Hears of changes to any key, told which one changed.
  KeyedSubscription watchEveryKey(void Function(String key) listener) {
    _everyKey.add(listener);
    return KeyedSubscription(() => _everyKey.remove(listener));
  }

  /// A listener cancelled by an earlier one in the same round, e.g. a
  /// widget disposed by a sibling's rebuild, is no longer called.
  void notify(String key) {
    final listeners = _byKey[key];
    if (listeners != null) {
      for (final listener in List<VoidCallback>.of(listeners)) {
        if (_byKey[key]?.contains(listener) ?? false) {
          listener();
        }
      }
    }
    for (final listener in List<void Function(String)>.of(_everyKey)) {
      if (_everyKey.contains(listener)) {
        listener(key);
      }
    }
  }
}

/// Stops a [KeyedListeners] registration; cancelling twice is harmless.
class KeyedSubscription {
  VoidCallback? _cancel;

  KeyedSubscription(this._cancel);

  void cancel() {
    final cancel = _cancel;
    _cancel = null;
    cancel?.call();
  }
}
