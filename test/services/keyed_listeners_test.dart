import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/keyed_listeners.dart';

void main() {
  test('a listener cancelled earlier in the same round is not called', () {
    final listeners = KeyedListeners();
    final calls = <String>[];
    late KeyedSubscription second;
    listeners.watch('key', () {
      calls.add('first');
      second.cancel();
    });
    second = listeners.watch('key', () => calls.add('second'));

    listeners.notify('key');

    expect(calls, ['first']);
  });

  test('a listener on every key cancelled mid-round is not called', () {
    final listeners = KeyedListeners();
    final calls = <String>[];
    late KeyedSubscription second;
    listeners.watchEveryKey((key) {
      calls.add('first');
      second.cancel();
    });
    second = listeners.watchEveryKey((key) => calls.add('second'));

    listeners.notify('key');

    expect(calls, ['first']);
  });

  test('a listener added during a round waits for the next one', () {
    final listeners = KeyedListeners();
    final calls = <String>[];
    listeners.watch('key', () {
      calls.add('first');
      listeners.watch('key', () => calls.add('added'));
    });

    listeners.notify('key');
    expect(calls, ['first']);
  });

  test('the last cancel tells the owner the key is unwatched', () {
    final unwatched = <String>[];
    final listeners = KeyedListeners(onUnwatched: unwatched.add);
    final first = listeners.watch('key', () {});
    final second = listeners.watch('key', () {});

    first.cancel();
    first.cancel();
    expect(unwatched, isEmpty);
    second.cancel();
    expect(unwatched, ['key']);
    expect(listeners.isWatched('key'), isFalse);
  });
}
