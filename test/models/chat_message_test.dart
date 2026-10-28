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
      'isEdited': false,
      'isVoiceMessage': false,
      'reactions': <Object>[],
      'readReceiptUserIds': <Object>[],
      'audioWaveform': <Object>[],
      'replyToEventId': r'$original',
      'sendState': 'sending',
    });

    expect(message.replyToEventId, r'$original');
    expect(message.isSending, isTrue);
  });
}
