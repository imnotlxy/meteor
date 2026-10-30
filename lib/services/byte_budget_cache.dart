import 'dart:collection';

/// Least-recently-used map whose eviction is driven by the total byte size of
/// its values rather than their count, so a few large originals and many
/// small thumbnails share one memory budget.
///
/// Entries for which [isRetained] holds (e.g. ones currently on screen) are
/// skipped by eviction; the cache may then exceed [maxBytes] until they are
/// released.
class ByteBudgetCache<V> {
  ByteBudgetCache({
    required this.maxBytes,
    required this.sizeOf,
    this.isRetained = _neverRetained,
  });

  final int maxBytes;
  final int Function(V value) sizeOf;
  final bool Function(String key) isRetained;

  final LinkedHashMap<String, V> _entries = LinkedHashMap<String, V>();
  int _totalBytes = 0;

  static bool _neverRetained(String key) => false;

  int get totalBytes => _totalBytes;

  int get length => _entries.length;

  bool containsKey(String key) => _entries.containsKey(key);

  /// Returns the value and marks it as most recently used.
  V? get(String key) {
    final value = _entries.remove(key);
    if (value != null) {
      _entries[key] = value;
    }
    return value;
  }

  void put(String key, V value) {
    final previous = _entries.remove(key);
    if (previous != null) {
      _totalBytes -= sizeOf(previous);
    }
    _entries[key] = value;
    _totalBytes += sizeOf(value);
    _evict(keep: key);
  }

  void remove(String key) {
    final previous = _entries.remove(key);
    if (previous != null) {
      _totalBytes -= sizeOf(previous);
    }
  }

  void clear() {
    _entries.clear();
    _totalBytes = 0;
  }

  /// Evicts down to [maxBytes] again; call once an entry stops being
  /// retained, since eviction otherwise only runs on [put].
  void trim() => _evict();

  void _evict({String? keep}) {
    if (_totalBytes <= maxBytes) {
      return;
    }
    final candidates = _entries.keys
        .where((key) => key != keep && !isRetained(key))
        .toList();
    for (final key in candidates) {
      if (_totalBytes <= maxBytes) {
        return;
      }
      remove(key);
    }
  }
}
