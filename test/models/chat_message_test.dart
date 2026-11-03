import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_media.dart';

ChatMessage _message({String body = '', String? fileSource}) => ChatMessage(
  id: 'id',
  senderId: '@edit:localhost',
  senderName: 'edit',
  body: body,
  fileSource: fileSource,
  fileName: fileSource == null ? null : 'report.pdf',
  timestamp: DateTime(2026),
);

final l10n = lookupAppLocalizations(const Locale('en'));
final zhHans = lookupAppLocalizations(
  const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
);

void main() {
  group('ChatMessage.hasAttachment', () {
    test('is true for file messages, whose edits replace the caption', () {
      final message = _message(fileSource: '{"url":"mxc://localhost/f"}');

      expect(message.hasAttachment, isTrue);
      expect(message.previewText(l10n), 'File: report.pdf');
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
      'isHighlighted': false,
      'canDelete': false,
      'canEdit': false,
      'canForward': false,
      'isPinned': false,
      'canPin': false,
      'isEdited': false,
      'isVoiceMessage': false,
      'isUnableToDecrypt': false,
      'isSticker': false,
      'isSpoiler': false,
      'reactions': <Object>[],
      'readReceiptUserIds': <Object>[],
      'audioWaveform': <Object>[],
      'replyToEventId': r'$original',
      'sendState': 'sending',
    });

    expect(message.replyToEventId, r'$original');
    expect(message.isSending, isTrue);
    expect(message.hasUnsentActions, isFalse);
  });

  test('waiting and failed local echoes offer retry and discard', () {
    expect(
      ChatMessageSendState.fromJson('waiting'),
      ChatMessageSendState.waiting,
    );
    for (final (state, hasActions) in const [
      (ChatMessageSendState.sending, false),
      (ChatMessageSendState.waiting, true),
      (ChatMessageSendState.failed, true),
      (null, false),
    ]) {
      final message = ChatMessage(
        id: 'id',
        senderId: '@me:localhost',
        senderName: 'me',
        body: 'hello',
        timestamp: DateTime(2026),
        isMe: true,
        sendState: state,
      );
      expect(message.hasUnsentActions, hasActions, reason: '$state');
    }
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

    expect(message.previewText(l10n), 'Sticker');
    expect(message.plainImageUrl, 'mxc://localhost/cat');
  });

  test('beside its picture, a message keeps only its caption', () {
    ChatMessage picture({String body = '', bool isSticker = false}) =>
        ChatMessage(
          id: 'id',
          senderId: '@a:localhost',
          senderName: 'a',
          body: body,
          imageSource: '{"url":"mxc://localhost/a"}',
          isSticker: isSticker,
          timestamp: DateTime(2026),
        );

    expect(picture().captionBesideImage, isNull);
    expect(picture(body: '  ').captionBesideImage, isNull);
    expect(picture(body: 'Sunset\nat sea').captionBesideImage, 'Sunset at sea');
    expect(
      picture(body: 'A waving cat', isSticker: true).captionBesideImage,
      'A waving cat',
    );
    expect(picture().imageLabel(l10n), 'Image');
    expect(picture(isSticker: true).imageLabel(l10n), 'Sticker');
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
      'isHighlighted': false,
      'canDelete': false,
      'canEdit': false,
      'canForward': false,
      'isPinned': false,
      'canPin': false,
      'isEdited': false,
      'isVoiceMessage': false,
      'isUnableToDecrypt': false,
      'isSpoiler': false,
      'reactions': <Object>[],
      'readReceiptUserIds': <Object>[],
      'audioWaveform': <Object>[],
    });

    expect(message.imageBlurhash, 'LEHV6nWB2yk8pyo0adR*.7kCMdnj');
    expect(message.hasImage, isTrue);
  });

  test('decodes whether the message mentions the user', () {
    final message = ChatMessage.fromJson({
      'id': 'mention',
      'isSystem': false,
      'senderId': '@bob:localhost',
      'senderName': 'bob',
      'body': 'hi me',
      'isSticker': false,
      'timestampMillis': 0,
      'isMe': false,
      'isHighlighted': true,
      'canDelete': false,
      'canEdit': false,
      'canForward': false,
      'isPinned': false,
      'canPin': false,
      'isEdited': false,
      'isVoiceMessage': false,
      'isUnableToDecrypt': false,
      'isSpoiler': false,
      'reactions': <Object>[],
      'readReceiptUserIds': <Object>[],
      'audioWaveform': <Object>[],
    });

    expect(message.isHighlighted, isTrue);
  });

  test('decodes MSC4193 media spoiler fields', () {
    final message = ChatMessage.fromJson({
      'id': 'img',
      'isSystem': false,
      'senderId': '@bob:localhost',
      'senderName': 'bob',
      'body': '',
      'imageSource': '{"url":"mxc://localhost/i"}',
      'isSticker': false,
      'timestampMillis': 0,
      'isMe': false,
      'isHighlighted': false,
      'canDelete': false,
      'canEdit': false,
      'canForward': false,
      'isPinned': false,
      'canPin': false,
      'isEdited': false,
      'isVoiceMessage': false,
      'isUnableToDecrypt': false,
      'isSpoiler': true,
      'spoilerReason': 'ending of the book',
      'reactions': <Object>[],
      'readReceiptUserIds': <Object>[],
      'audioWaveform': <Object>[],
    });

    expect(message.isSpoiler, isTrue);
    expect(message.spoilerReason, 'ending of the book');
    expect(message.previewText(l10n), 'Image');
  });

  test('decodes media spoiler flags of gallery items', () {
    final item = RoomMediaItem.fromJson({
      'messageId': 'img',
      'imageSource': '{"url":"mxc://localhost/i"}',
      'timestampMillis': 0,
      'isSpoiler': true,
    });
    expect(item.isSpoiler, isTrue);
  });

  group('a deleted message', () {
    ChatMessage deleted({
      required ChatRedaction redaction,
      bool isMe = false,
    }) => ChatMessage(
      id: 'deleted',
      isSystem: true,
      senderId: isMe ? '@me:localhost' : '@bob:localhost',
      senderName: isMe ? 'Me' : 'Bob',
      body: '',
      isMe: isMe,
      redaction: redaction,
      timestamp: DateTime(2026),
    );

    test('names a sender who deleted their own message', () {
      final message = deleted(
        redaction: const ChatRedaction(
          redactedById: '@bob:localhost',
          redactedByName: 'Bob',
        ),
      );

      expect(message.displayBody(l10n), 'Bob deleted a message');
    });

    test('names the moderator, the sender and the reason', () {
      final message = deleted(
        redaction: const ChatRedaction(
          redactedById: '@carol:localhost',
          redactedByName: 'Carol',
          reason: 'Off topic',
        ),
      );

      expect(
        message.displayBody(l10n),
        "Carol deleted Bob's message. Reason: Off topic",
      );
      expect(message.displayBody(zhHans), 'Carol 删除了 Bob 的消息，原因：Off topic');
    });

    test('speaks to the user about their own deletions', () {
      const byMe = ChatRedaction(
        redactedById: '@me:localhost',
        redactedByName: 'Me',
        isRedactedByMe: true,
      );

      expect(
        deleted(redaction: byMe, isMe: true).displayBody(l10n),
        'You deleted a message',
      );
      expect(
        deleted(redaction: byMe, isMe: true).displayBody(zhHans),
        '你删除了一条消息',
      );
      expect(
        deleted(redaction: byMe).displayBody(l10n),
        "You deleted Bob's message",
      );
    });

    test('falls back to a plain note when the deleter is unknown', () {
      final message = deleted(redaction: const ChatRedaction());

      expect(message.displayBody(l10n), 'Message deleted');
    });

    test('is quoted in replies as deleted', () {
      final message = deleted(
        redaction: const ChatRedaction(
          redactedById: '@bob:localhost',
          redactedByName: 'Bob',
        ),
      );

      expect(message.previewText(l10n), 'Message deleted');
    });

    test('decodes its redaction', () {
      final message = ChatMessage.fromJson({
        'id': 'deleted',
        'eventId': r'$deleted',
        'isSystem': true,
        'senderId': '@bob:localhost',
        'senderName': 'Bob',
        'body': '',
        'timestampMillis': 0,
        'isMe': false,
        'isHighlighted': false,
        'canDelete': false,
        'canEdit': false,
        'canForward': false,
        'isPinned': false,
        'canPin': false,
        'isEdited': false,
        'isVoiceMessage': false,
        'isUnableToDecrypt': false,
        'isSticker': false,
        'isSpoiler': false,
        'reactions': <Object>[],
        'readReceiptUserIds': <Object>[],
        'audioWaveform': <Object>[],
        'redaction': {
          'redactedById': '@carol:localhost',
          'redactedByName': 'Carol',
          'isRedactedByMe': false,
          'reason': 'Spam',
        },
      });

      expect(message.isDeleted, isTrue);
      expect(message.redaction?.redactedById, '@carol:localhost');
      expect(message.redaction?.reason, 'Spam');
    });
  });
}
