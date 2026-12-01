import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/typing_users.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/typing_store.dart';

import '../support/fake_native.dart';

class _FakeNative extends FakeNative {
  _FakeNative() {
    responses['all_typing_users'] = (_) => allTypingUsers.future;
  }

  Completer<List<Object?>> allTypingUsers = Completer();
}

Map<String, Object?> _typing(String roomId, List<String> names) => {
  'roomId': roomId,
  'users': [
    for (final name in names)
      {'userId': '@$name:localhost', 'displayName': name},
  ],
};

List<String> _names(TypingStore store, String roomId) => [
  for (final user in store.watch(roomId).value) user.displayName,
];

void main() {
  late _FakeNative native;
  late TypingStore store;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    store = TypingStore.forTesting();
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  test('a reload shows the lists Rust holds and drops ended ones', () async {
    store.apply(TypingUsers.fromJson(_typing('!stale:localhost', ['alice'])));
    final reload = store.reload();
    native.allTypingUsers.complete([
      _typing('!a:localhost', ['bob']),
    ]);
    await reload;

    expect(_names(store, '!a:localhost'), ['bob']);
    expect(_names(store, '!stale:localhost'), isEmpty);
  });

  test('an event during a reload wins over the fetched list', () async {
    final reload = store.reload();
    store.apply(TypingUsers.fromJson(_typing('!a:localhost', [])));
    native.allTypingUsers.complete([
      _typing('!a:localhost', ['bob']),
    ]);
    await reload;

    expect(_names(store, '!a:localhost'), isEmpty);
  });

  test('clear empties every list', () {
    store.apply(TypingUsers.fromJson(_typing('!a:localhost', ['bob'])));
    final watched = store.watch('!a:localhost');
    store.dispose();
    expect(watched.value, isEmpty);
  });
}
