import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';

const _roomId = '!room:localhost';
const _fetch = 'message_media_file';

const _tooLarge = NativeCommandResult(
  ok: false,
  error: 'The file is larger than the media cache',
  errorCode: 'tooLarge',
  json: null,
  bytes: null,
);

ChatMessage _voice(String id, {int? size = 12000}) => ChatMessage(
  id: id,
  senderId: '@alice:localhost',
  senderName: 'Alice',
  body: '',
  content: AudioContent(
    ChatAudio(
      source: 'mxc://localhost/$id',
      mimeType: 'audio/ogg',
      duration: const Duration(seconds: 4),
      size: size,
      fileName: '$id.ogg',
    ),
    isVoiceMessage: true,
  ),
  timestamp: DateTime(2026),
);

void main() {
  late FakeNative native;
  final repository = MessageAudioRepository.instance;

  String keyOf(ChatMessage message) =>
      repository.buildKey(_roomId, message.audio!.source);

  setUp(() {
    native = FakeNative(
      responses: {
        _fetch: {'path': '/cache/voice.ogg', 'lease': 1},
      },
    );
    MeteorNative.instanceForTesting = native;
    repository.clear();
  });

  tearDown(() {
    repository.clear();
    MeteorNative.instanceForTesting = null;
  });

  test('a preload fetches no more than its limit', () async {
    final message = _voice('short');

    repository.preload(roomId: _roomId, message: message);
    await pumpEventQueue();

    expect(native.argsOf(_fetch).single['maxBytes'], 2 * 1024 * 1024);
    expect(repository.cachedPathFor(keyOf(message)), '/cache/voice.ogg');
  });

  test('a short message declared larger than the limit is not preloaded', () {
    repository.preload(
      roomId: _roomId,
      message: _voice(
        'heavy',
        size: MessageAudioRepository.preloadSizeLimit + 1,
      ),
    );

    expect(native.argsOf(_fetch), isEmpty);
  });

  test('a preload that turns out too large shows no failure and is not '
      'tried again, and asking for the file fetches all of it', () async {
    native.responses[_fetch] = _tooLarge;
    final message = _voice('lying');
    final key = keyOf(message);

    repository.preload(roomId: _roomId, message: message);
    await pumpEventQueue();
    repository.preload(roomId: _roomId, message: message);
    await pumpEventQueue();

    expect(native.argsOf(_fetch), hasLength(1));
    expect(repository.isUnavailable(key), isFalse);
    expect(repository.isPending(key), isFalse);

    native.responses[_fetch] = {'path': '/cache/voice.ogg', 'lease': 2};
    await repository.request(roomId: _roomId, message: message);

    expect(native.argsOf(_fetch).last.containsKey('maxBytes'), isFalse);
    expect(repository.cachedPathFor(key), '/cache/voice.ogg');
  });

  test('a file asked for does not wait behind its preload', () async {
    final preloading = native.gates[_fetch] = Completer<void>();
    final message = _voice('tapped');
    final key = keyOf(message);
    repository.preload(roomId: _roomId, message: message);
    await pumpEventQueue();

    native.gates.remove(_fetch);
    await repository.request(roomId: _roomId, message: message);

    expect(native.argsOf(_fetch), hasLength(2));
    expect(native.argsOf(_fetch).last.containsKey('maxBytes'), isFalse);
    expect(repository.cachedPathFor(key), '/cache/voice.ogg');

    native.responses[_fetch] = _tooLarge;
    preloading.complete();
    await pumpEventQueue();
    expect(repository.cachedPathFor(key), '/cache/voice.ogg');
    expect(repository.isUnavailable(key), isFalse);
  });
}
