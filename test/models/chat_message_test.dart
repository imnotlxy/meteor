import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';

ChatMessage _message({String body = '', String? fileSource}) => ChatMessage(
  id: 'id',
  senderId: '@edit:localhost',
  senderName: 'edit',
  body: body,
  fileSource: fileSource,
  fileName: fileSource == null ? null : 'report.pdf',
  timestamp: DateTime(2026),
);

void main() {
  group('ChatMessage.hasAttachment', () {
    test('is true for file messages, whose edits replace the caption', () {
      final message = _message(fileSource: '{"url":"mxc://localhost/f"}');

      expect(message.hasAttachment, isTrue);
      expect(message.previewText, 'File: report.pdf');
    });

    test('is false for text messages', () {
      expect(_message(body: 'hello').hasAttachment, isFalse);
    });
  });

  test('decodes the reply target of a pending local echo', () {
    final message = ChatMessage.fromJson({
      'id': 'local',
      'isSystem': false,
      'senderId': '@edit:localhost',
      'senderName': 'edit',
      'body': 'reply',
      'timestampMillis': 0,
      'isMe': true,
      'canDelete': false,
      'canEdit': false,
      'canForward': false,
      'isPinned': false,
      'canPin': false,
      'isEdited': false,
      'isVoiceMessage': false,
      'isSticker': false,
      'reactions': <Object>[],
      'readReceiptUserIds': <Object>[],
      'audioWaveform': <Object>[],
      'replyToEventId': r'$original',
      'sendState': 'sending',
    });

    expect(message.replyToEventId, r'$original');
    expect(message.isSending, isTrue);
  });

  test('stickers preview as stickers and expose their mxc URI', () {
    final message = ChatMessage(
      id: 'id',
      senderId: '@sticker:localhost',
      senderName: 'sticker',
      body: 'A waving cat',
      imageSource: '{"url":"mxc://localhost/cat"}',
      isSticker: true,
      timestamp: DateTime(2026),
    );

    expect(message.previewText, 'Sticker');
    expect(message.plainImageUrl, 'mxc://localhost/cat');
  });

  test('decodes the image blurhash', () {
    final message = ChatMessage.fromJson({
      'id': 'image',
      'isSystem': false,
      'senderId': '@bob:localhost',
      'senderName': 'bob',
      'body': '',
      'imageSource': '{"url":"mxc://localhost/i"}',
      'imageBlurhash': 'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
      'imageWidth': 640,
      'imageHeight': 480,
      'isSticker': false,
      'timestampMillis': 0,
      'isMe': false,
      'canDelete': false,
      'canEdit': false,
      'canForward': false,
      'isPinned': false,
      'canPin': false,
      'isEdited': false,
      'isVoiceMessage': false,
      'reactions': <Object>[],
      'readReceiptUserIds': <Object>[],
      'audioWaveform': <Object>[],
    });

    expect(message.imageBlurhash, 'LEHV6nWB2yk8pyo0adR*.7kCMdnj');
    expect(message.hasImage, isTrue);
  });
}
