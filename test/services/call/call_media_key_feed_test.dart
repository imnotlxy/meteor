import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_media_key_feed.dart';

CallMediaKey key(int index, {String? identity, String room = '!call:x'}) =>
    CallMediaKey(
      roomId: room,
      participantIdentity: identity,
      index: index,
      key: base64.encode([index, 0xff]),
    );

class RecordingKeyProvider implements KeyProvider {
  final List<String> keys = [];

  @override
  Future<void> setRawKey(
    Uint8List key, {
    String? participantId,
    int? keyIndex,
  }) async => keys.add('$participantId $keyIndex ${key.toList()}');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('a media key reads as CallMediaKeyData writes it, and keeps it out '
      'of its description', () {
    final key = CallMediaKey.fromJson({
      'roomId': '!call:x',
      'participantIdentity': null,
      'index': 255,
      'key': 'c2VjcmV0',
      'unverifiedDevice': false,
    });

    expect(key.participantIdentity, isNull);
    expect(key.index, 255);
    expect(key.key, 'c2VjcmV0');
    expect(key.unverifiedDevice, isFalse);
    expect(key.toString(), isNot(contains('c2VjcmV0')));
  });

  test('a key from a device nobody can vouch for says so', () {
    final key = CallMediaKey.fromJson({
      'roomId': '!call:x',
      'participantIdentity': '@bob:x|bob',
      'index': 0,
      'key': 'c2VjcmV0',
      'unverifiedDevice': true,
    });

    expect(key.unverifiedDevice, isTrue);
  });

  test('the known keys come first, then those told of meanwhile, and only '
      'those of the room', () async {
    final updates = StreamController<CallMediaKey>();
    final known = Completer<List<CallMediaKey>>();
    final put = <String>[];
    final feed = CallMediaKeyFeed.start(
      roomId: '!call:x',
      updates: updates.stream,
      known: () => known.future,
      sink: (key) async => put.add('${key.participantIdentity}:${key.index}'),
    );

    updates.add(key(2, identity: 'bob'));
    updates.add(key(9, identity: 'bob', room: '!other:x'));
    await pumpEventQueue();
    known.complete([key(0), key(1, identity: 'bob')]);
    final started = await feed;
    updates.add(key(1));
    await pumpEventQueue();

    expect(put, ['null:0', 'bob:1', 'bob:2', 'null:1']);
    await started.stop();
    await updates.close();
  });

  test('a participant key goes into its key ring and the own one also '
      'becomes the key media is sent under', () async {
    final provider = RecordingKeyProvider();
    final ownIndices = <int>[];
    final sink = keyProviderSink(
      provider,
      localIdentity: 'me',
      setOwnKeyIndex: (index) async => ownIndices.add(index),
    );

    await sink(key(3, identity: 'bob'));
    await sink(key(200));

    expect(provider.keys, ['bob 3 [3, 255]', 'me 200 [200, 255]']);
    expect(ownIndices, [200]);
  });
}
