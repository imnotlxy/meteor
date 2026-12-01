import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Counts how often widgets were built again, by their type, until the test
/// ends. A widget's first build does not count, so make the counter before
/// pumping what it is to count, and [reset] it before what the test does.
class RebuildCounter {
  RebuildCounter() {
    final previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      previous?.call(element, builtOnce);
      if (_built[element] ?? false) {
        final type = element.widget.runtimeType;
        _counts[type] = (_counts[type] ?? 0) + 1;
      }
      _built[element] = true;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previous);
  }

  final _built = Expando<bool>();
  final Map<Type, int> _counts = {};

  /// How often widgets of type [T] were built again since [reset].
  int of<T extends Widget>() => _counts[T] ?? 0;

  /// Every count by the name of its type, to tell what a failing test saw.
  Map<String, int> get all => {
    for (final entry in _counts.entries) '${entry.key}': entry.value,
  };

  void reset() => _counts.clear();
}
