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
}
