import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';

const _imageSource = '{"url":"mxc://localhost/cat"}';
const _fileSource = '{"url":"mxc://localhost/f"}';

/// What `MessageContent` in `native/meteor-dto/src/messages.rs` encodes for
/// each kind, as `meteor-timeline` projects it.
final _encoded = <String, Map<String, Object?>>{
  'text': {'kind': 'text'},
  'notice': {'kind': 'notice'},
  'emote': {'kind': 'emote'},
  'image': {
    'kind': 'image',
    'image': {
      'source': _imageSource,
      'thumbnailSource': '{"url":"mxc://localhost/t"}',
      'blurhash': 'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
      'width': 10,
      'height': 20,
      'fileName': 'cat.png',
      'mimeType': 'image/png',
      'size': 30,
      'isAnimated': null,
    },
    'spoiler': null,
  },
  'spoilerImage': {
    'kind': 'image',
    'image': {'source': _imageSource},
    'spoiler': {'reason': 'plot'},
  },
  'sticker': {
    'kind': 'sticker',
    'image': {'source': _imageSource, 'fileName': null},
  },
  'video': {
    'kind': 'video',
    'file': {
      'source': '{"url":"mxc://localhost/clip"}',
      'name': 'clip.mp4',
      'mimeType': 'video/mp4',
      'size': 1000,
    },
    'video': {
      'thumbnailSource': '{"url":"mxc://localhost/thumb"}',
      'blurhash': null,
      'durationMillis': 1500,
      'width': 640,
      'height': 360,
      'loops': false,
    },
    'spoiler': {'reason': null},
  },
  'audio': {
    'kind': 'audio',
    'audio': {
      'source': '{"url":"mxc://localhost/song"}',
      'mimeType': 'audio/mpeg',
      'durationMillis': null,
      'size': 4000,
      'fileName': 'song.mp3',
      'waveform': <int>[],
    },
  },
  'voice': {
    'kind': 'voice',
    'audio': {
      'source': '{"url":"mxc://localhost/a"}',
      'mimeType': null,
      'durationMillis': 1500,
      'size': null,
      'fileName': 'a.ogg',
      'waveform': [0, 512, 1024],
    },
  },
  'file': {
    'kind': 'file',
    'file': {
      'source': _fileSource,
      'name': 'report.pdf',
      'mimeType': 'application/pdf',
      'size': 12345,
    },
  },
  'poll': {
    'kind': 'poll',
    'poll': {
      'question': 'Lunch?',
      'answers': <Object>[],
      'totalVotes': 0,
      'hasVotes': false,
      'maxSelections': 1,
      'hideResultsUntilClosed': false,
      'resultsVisible': true,
      'isClosed': false,
    },
  },
  'call': {
    'kind': 'call',
    'call': {
      'intent': null,
      'outcome': 'ended',
      'isOutgoing': true,
      'isOpen': false,
      'startedAtMillis': 1000,
      'endedAtMillis': 2000,
      'participants': <Object>[],
      'decliners': <Object>[],
    },
  },
  'roomEvent': {
    'kind': 'roomEvent',
    'event': {
      'kind': 'roomNameChanged',
      'senderName': 'Alice',
      'senderIsMe': false,
      'targetName': null,
      'targetIsMe': false,
      'value': 'Lobby',
      'previousValue': null,
    },
  },
  'redacted': {
    'kind': 'redacted',
    'redaction': {
      'redactedById': '@carol:localhost',
      'redactedByName': 'Carol',
      'isRedactedByMe': false,
      'reason': 'Spam',
    },
  },
  'unableToDecrypt': {'kind': 'unableToDecrypt'},
};

MessageContent _decode(String name) => MessageContent.fromJson(_encoded[name]!);

void main() {
  test('text kinds keep apart', () {
    expect(_decode('text'), same(TextContent.text));
    expect(_decode('notice'), same(TextContent.notice));
    expect(_decode('emote'), same(TextContent.emote));
  });

  test('an image carries its picture and no spoiler unless marked', () {
    final image = _decode('image') as ImageContent;
    expect(image.image.source, _imageSource);
    expect(image.image.thumbnailSource, '{"url":"mxc://localhost/t"}');
    expect(image.image.blurhash, 'LEHV6nWB2yk8pyo0adR*.7kCMdnj');
    expect((image.image.width, image.image.height), (10, 20));
    expect(image.image.fileName, 'cat.png');
    expect(image.image.mimeType, 'image/png');
    expect(image.image.size, 30);
    expect(image.image.isAnimated, isNull);
    expect(image.spoiler, isNull);

    final hidden = _decode('spoilerImage') as ImageContent;
    expect(hidden.spoiler?.reason, 'plot');
  });

  test('a sticker is a picture of its own kind', () {
    final sticker = _decode('sticker') as StickerContent;
    expect(sticker.image.source, _imageSource);
  });

  test('a video carries its file, its frames and a spoiler without reason', () {
    final video = _decode('video') as VideoContent;
    expect(video.file.name, 'clip.mp4');
    expect(video.file.mimeType, 'video/mp4');
    expect(video.file.size, 1000);
    expect(video.video.thumbnailSource, '{"url":"mxc://localhost/thumb"}');
    expect(video.video.duration, const Duration(milliseconds: 1500));
    expect((video.video.width, video.video.height), (640, 360));
    expect(video.spoiler, isNotNull);
    expect(video.spoiler?.reason, isNull);
  });

  test('audio and voice messages share their kind of content', () {
    final audio = _decode('audio') as AudioContent;
    expect(audio.isVoiceMessage, isFalse);
    expect(audio.audio.fileName, 'song.mp3');
    expect(audio.audio.duration, isNull);
    expect(audio.audio.size, 4000);

    final voice = _decode('voice') as AudioContent;
    expect(voice.isVoiceMessage, isTrue);
    expect(voice.audio.duration, const Duration(milliseconds: 1500));
    expect(voice.audio.waveform, [0, 512, 1024]);
  });

  test('a file carries its name and source', () {
    final file = _decode('file') as FileContent;
    expect(file.file.source, _fileSource);
    expect(file.file.name, 'report.pdf');
    expect(file.file.mimeType, 'application/pdf');
    expect(file.file.size, 12345);
  });

  test('polls, calls, room events, deletions and undecryptable messages', () {
    expect((_decode('poll') as PollContent).poll.question, 'Lunch?');
    final call = (_decode('call') as CallContent).call;
    expect(call.outcome, ChatCallOutcome.ended);
    expect(
      (_decode('roomEvent') as RoomEventContent).event.kind,
      RoomEventKind.roomNameChanged,
    );
    expect((_decode('redacted') as RedactedContent).redaction.reason, 'Spam');
    expect(_decode('unableToDecrypt'), isA<UndecryptableContent>());
  });

  test('a kind this client does not know shows as text', () {
    expect(
      MessageContent.fromJson({'kind': 'location', 'geoUri': 'geo:0,0'}),
      same(TextContent.text),
    );
  });

  test('only calls, room events and deletions are system rows', () {
    for (final MapEntry(key: name, value: json) in _encoded.entries) {
      final message = ChatMessage(
        id: name,
        senderId: '@alice:localhost',
        senderName: 'Alice',
        body: '',
        content: MessageContent.fromJson(json),
        timestamp: DateTime(2026),
      );
      expect(
        message.isSystem,
        const {'call', 'roomEvent', 'redacted'}.contains(name),
        reason: name,
      );
      expect(
        message.hasAttachment,
        const {
          'image',
          'spoilerImage',
          'sticker',
          'video',
          'audio',
          'voice',
          'file',
        }.contains(name),
        reason: name,
      );
    }
  });
}
