import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/presence_store.dart';

import '../support/fake_native.dart';

/// Answers `user_presences` once the test completes [answer], recording
/// which users each lookup asked for.
class _PresenceNative extends FakeNative {
  _PresenceNative();

  final List<List<String>> lookups = [];
  Completer<void> held = Completer()..complete();

  @override
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    final userIds = (args['userIds'] as List<Object?>).cast<String>();
    lookups.add(userIds);
    await held.future;
    return commandAnswer([
      for (final userId in userIds)
        {
          'userId': userId,
          'presence': 'online',
          'lastActiveMillis': null,
          'currentlyActive': true,
          'statusMsg': null,
        },
    ]);
  }
}

void _listener() {}

void main() {
  late _PresenceNative native;
  late PresenceStore store;

  setUp(() {
    native = _PresenceNative();
    MeteorNative.instanceForTesting = native;
    store = AccountScope.forTesting.presence;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  test('keeps a user only while someone listens', () async {
    final watched = store.watch('@a:localhost')..addListener(_listener);
    await pumpEventQueue();
    expect(store.watchedUserIds, ['@a:localhost']);
    expect(watched.value.state, PresenceState.online);

    watched.removeListener(_listener);
    expect(store.watchedUserIds, isEmpty);
  });

  test('watchers of the same user share its presence', () async {
    final first = store.watch('@a:localhost');
    final second = store.watch('@a:localhost');
    first.addListener(_listener);
    second.addListener(_listener);
    await pumpEventQueue();
    expect(native.lookups, [
      ['@a:localhost'],
    ]);

    store.apply([
      UserPresence(userId: '@a:localhost', state: PresenceState.unknown),
    ]);
    expect(first.value.state, PresenceState.unknown);
    expect(second.value.state, PresenceState.unknown);

    first.removeListener(_listener);
    expect(store.watchedUserIds, ['@a:localhost']);
    expect(store.watch('@a:localhost'), same(second));
    second.removeListener(_listener);
    expect(store.watchedUserIds, isEmpty);
  });

  test('the next account looks up no one the previous one watched', () async {
    store.watch('@previous:localhost').addListener(_listener);
    await pumpEventQueue();
    AccountScope.endForTesting();

    store = AccountScope.forTesting.presence;
    await pumpEventQueue();

    expect(store.watchedUserIds, isEmpty);
    expect(native.lookups, [
      ['@previous:localhost'],
    ]);
  });

  test('a lookup answered after logout is dropped', () async {
    native.held = Completer();
    final watched = store.watch('@a:localhost')..addListener(_listener);
    await pumpEventQueue();

    AccountScope.endForTesting();
    native.held.complete();
    await pumpEventQueue();

    expect(watched.value.state, PresenceState.unknown);
  });
}
