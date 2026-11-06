import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/counted_listeners.dart';

class _Notifier extends ChangeNotifier with CountedListeners {
  final List<String> calls = [];

  @override
  void onFirstListener() => calls.add('first (hasListeners: $hasListeners)');

  @override
  void onNoListeners() => calls.add('none (hasListeners: $hasListeners)');

  void notify() => notifyListeners();
}

void main() {
  void listener() {}
  void other() {}

  test('tells of the first listener and the last only', () {
    final notifier = _Notifier();

    notifier.addListener(listener);
    notifier.addListener(other);
    expect(notifier.isListenedTo, isTrue);
    notifier.removeListener(other);
    expect(notifier.calls, ['first (hasListeners: false)']);

    notifier.removeListener(listener);

    expect(notifier.isListenedTo, isFalse);
    expect(notifier.calls, [
      'first (hasListeners: false)',
      'none (hasListeners: false)',
    ]);
  });

  test('starts over after the last listener left', () {
    final notifier = _Notifier();
    notifier.addListener(listener);
    notifier.removeListener(listener);

    notifier.addListener(listener);

    expect(notifier.calls, hasLength(3));
  });

  test('a listener removing itself while notified counts as gone at once', () {
    final notifier = _Notifier();
    late final VoidCallback once;
    bool? wasListenedTo;
    once = () {
      notifier.removeListener(once);
      wasListenedTo = notifier.isListenedTo;
    };
    notifier.addListener(once);

    notifier.notify();

    expect(wasListenedTo, isFalse);
    expect(notifier.calls.last, startsWith('none'));
  });

  test('removing more than was added does nothing', () {
    final notifier = _Notifier();

    notifier.removeListener(listener);

    expect(notifier.calls, isEmpty);
    notifier.addListener(listener);
    expect(notifier.calls, hasLength(1));
  });
}
