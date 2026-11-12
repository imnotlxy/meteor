import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/room_member_profiles.dart';

/// Answers each `room_member_profiles` lookup with the next of [answers]:
/// the user ids to find, and those whose lookup failed.
class _LookupNative extends MeteorNative {
  _LookupNative() : super.forTesting();

  final List<List<String>> lookups = [];
  final List<String> rooms = [];
  final List<Completer<(List<String>, List<String>)>> answers = [];

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    expect(name, 'room_member_profiles');
    lookups.add((args['userIds']! as List).cast<String>());
    rooms.add(args['roomId']! as String);
    final answer = Completer<(List<String>, List<String>)>();
    answers.add(answer);
    final (found, failed) = await answer.future;
    return NativeCommandResult(
      ok: true,
      error: null,
      json: jsonEncode({
        'profiles': [
          for (final userId in found)
            {'userId': userId, 'displayName': 'N $userId', 'avatarUrl': null},
        ],
        'failedUserIds': failed,
      }),
      bytes: null,
    );
  }
}

void main() {
  late _LookupNative native;

  setUp(() => MeteorNative.instanceForTesting = native = _LookupNative());
  tearDown(() => MeteorNative.instanceForTesting = null);

  test('looks every user up once, and retries only failed lookups', () async {
    final store = RoomMemberProfileStore.detached('!r:x');
    addTearDown(store.release);
    var notifications = 0;
    store.addListener(() => notifications++);

    store.request(['@a:x', '@b:x', '@c:x', '@a:x']);
    store.request(['@a:x']);
    expect(native.lookups, [
      ['@a:x', '@b:x', '@c:x'],
    ]);

    native.answers.single.complete((['@a:x'], ['@c:x']));
    await pumpEventQueue();
    expect(store['@a:x']?.displayName, 'N @a:x');
    expect(store['@b:x'], isNull);
    expect(notifications, 1);

    store.request(['@a:x', '@b:x', '@c:x']);
    expect(native.lookups.last, ['@c:x']);
  });

  testWidgets('rows shown in one frame are looked up together, once', (
    tester,
  ) async {
    final store = RoomMemberProfileStore.detached('!r:x');
    addTearDown(store.release);

    store
      ..requestShown('@a:x')
      ..requestShown('@b:x')
      ..requestShown('@a:x');
    expect(native.lookups, isEmpty);
    await tester.pump();
    expect(native.lookups, [
      ['@a:x', '@b:x'],
    ]);

    native.answers.single.complete((['@a:x', '@b:x'], <String>[]));
    await tester.pump();
    store
      ..requestShown('@a:x')
      ..requestShown('@c:x');
    await tester.pump();
    expect(native.lookups.last, ['@c:x']);
    native.answers.last.complete((<String>[], <String>[]));
  });

  test('the pages of a room share one store until the last lets go', () {
    final room = RoomMemberProfileStore.acquire('!shared:x');
    final thread = RoomMemberProfileStore.acquire('!shared:x');
    expect(identical(room, thread), isTrue);

    room.release();
    thread.request(['@a:x']);
    expect(native.lookups, [
      ['@a:x'],
    ]);
    thread.release();

    final reopened = RoomMemberProfileStore.acquire('!shared:x');
    addTearDown(reopened.release);
    expect(identical(reopened, thread), isFalse);
  });

  testWidgets(
    'search senders known only by user id are looked up where they spoke, '
    'each once',
    (tester) async {
      final profiles = SearchSenderProfiles();
      addTearDown(profiles.dispose);
      var notifications = 0;
      profiles.addListener(() => notifications++);
      MessageSender sender(String userId, [String? roomId]) => MessageSender(
        profile: RoomMemberProfile(userId: userId, displayName: userId),
        profileRoomId: roomId,
      );
      profiles.learn([
        sender('@a:x', '!spoke:x'),
        sender('@b:x', '!other:x'),
        sender('@named:x'),
      ]);
      profiles.learn([sender('@a:x', '!other:x')]);

      for (final userId in ['@a:x', '@named:x', '@b:x', '@a:x']) {
        profiles.requestShown(userId);
      }
      await tester.pump();
      expect(native.rooms, ['!spoke:x', '!other:x']);
      expect(native.lookups, [
        ['@a:x'],
        ['@b:x'],
      ]);

      native.answers[0].complete((['@a:x'], <String>[]));
      native.answers[1].complete((<String>[], <String>[]));
      await tester.pump();
      expect(notifications, 1);
      expect(
        profiles
            .resolve(const RoomMemberProfile(userId: '@a:x', displayName: 'a'))
            .displayName,
        'N @a:x',
      );
      expect(
        profiles
            .resolve(const RoomMemberProfile(userId: '@b:x', displayName: 'b'))
            .displayName,
        'b',
      );

      profiles
        ..requestShown('@a:x')
        ..requestShown('@b:x');
      await tester.pump();
      expect(native.lookups, hasLength(2), reason: 'found or without one');
    },
  );
}
