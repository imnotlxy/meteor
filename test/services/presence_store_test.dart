import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/presence_store.dart';

/// Answers `user_presences` once the test completes [answer], recording
/// which users each lookup asked for.
class _PresenceNative extends MeteorNative {
  _PresenceNative() : super.forTesting();

  final List<List<String>> lookups = [];
  Completer<void> answer = Completer()..complete();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    final userIds = (args['userIds'] as List<Object?>).cast<String>();
    lookups.add(userIds);
    await answer.future;
    return NativeCommandResult(
      ok: true,
      error: null,
      json: jsonEncode([
        for (final userId in userIds)
          {
            'userId': userId,
            'presence': 'online',
            'lastActiveMillis': null,
            'currentlyActive': true,
            'statusMsg': null,
          },
      ]),
      bytes: null,
    );
  }
}

void _listener() {}

void main() {
  late _PresenceNative native;
  late PresenceStore store;

  setUp(() {
    native = _PresenceNative();
    MeteorNative.instanceForTesting = native;
    store = PresenceStore.forTesting();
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

    store.apply([UserPresence.unknown('@a:localhost')]);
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
    AccountSession.end();
    store.clear();

    store.reload();
    await pumpEventQueue();

    expect(store.watchedUserIds, isEmpty);
    expect(native.lookups, [
      ['@previous:localhost'],
    ]);
  });

  test('a lookup answered after logout is dropped', () async {
    native.answer = Completer();
    final watched = store.watch('@a:localhost')..addListener(_listener);
    await pumpEventQueue();

    AccountSession.end();
    store.clear();
    native.answer.complete();
    await pumpEventQueue();

    expect(watched.value.state, PresenceState.unknown);
  });
}
