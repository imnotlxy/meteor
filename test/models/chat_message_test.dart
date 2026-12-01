import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_media.dart';

import '../support/builders.dart';

ChatMessage _message({String body = '', String? fileSource}) => chatMessage(
  id: 'id',
  senderId: '@edit:localhost',
  senderName: 'edit',
  body: body,
  content: fileSource == null
      ? TextContent.text
      : FileContent(ChatMediaFile(source: fileSource, name: 'report.pdf')),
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

  test('decodes who held back a failed local echo', () {
    final message = ChatMessage.fromJson(
      chatMessageJson(
        id: 'local',
        senderId: '@me:localhost',
        senderName: 'me',
        body: 'secret',
        isMe: true,
        sendState: 'failed',
        sendFailure: {
          'kind': 'verifiedIdentityChanged',
          'users': [
            {'userId': '@bob:localhost', 'displayName': 'Bob'},
          ],
        },
      ),
    );

    final failure = message.sendFailure;
    expect(message.isSendFailed, isTrue);
    expect(failure, isA<ChatSendFailureIdentityChanged>());
    final users = (failure! as ChatSendFailureIdentityChanged).users;
    expect(users.single.userId, '@bob:localhost');
    expect(users.single.displayName, 'Bob');
  });

  test('decodes a held back edit of a sent message as what to act on', () {
    final message = ChatMessage.fromJson(
      chatMessageJson(
        id: r'$sent',
        eventId: r'$sent',
        senderId: '@me:localhost',
        senderName: 'me',
        body: 'after',
        isMe: true,
        canDelete: true,
        canEdit: true,
        canForward: true,
        canPin: true,
        isEdited: true,
        failedChange: {
          'transactionId': 'edit',
          'failure': {
            'kind': 'verifiedIdentityChanged',
            'users': [
              {'userId': '@bob:localhost', 'displayName': 'Bob'},
            ],
          },
        },
      ),
    );

    expect(message.isSendFailed, isFalse);
    expect(message.showsSendFailure, isTrue);
    expect(message.unsentTransactionId, 'edit');
    expect(message.unsentIsChange, isTrue);
    expect(message.unsentFailure, isA<ChatSendFailureIdentityChanged>());
  });

  test('decodes the reply target of a pending local echo', () {
    final message = ChatMessage.fromJson(
      chatMessageJson(
        id: 'local',
        senderId: '@edit:localhost',
        senderName: 'edit',
        body: 'reply',
        isMe: true,
        replyToEventId: r'$original',
        sendState: 'sending',
      ),
    );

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
      final message = chatMessage(
        id: 'id',
        senderId: '@me:localhost',
        senderName: 'me',
        body: 'hello',
        isMe: true,
        sendState: state,
      );
      expect(message.hasUnsentActions, hasActions, reason: '$state');
    }
  });

  test('stickers preview as stickers and expose their mxc URI', () {
    final message = chatMessage(
      id: 'id',
      senderId: '@sticker:localhost',
      senderName: 'sticker',
      body: 'A waving cat',
      content: const StickerContent(
        ChatImage(source: '{"url":"mxc://localhost/cat"}'),
      ),
    );

    expect(message.previewText(l10n), 'Sticker');
    expect(message.image?.plainUrl, 'mxc://localhost/cat');
  });

  test('beside its picture, a message keeps only its caption', () {
    const image = ChatImage(source: '{"url":"mxc://localhost/a"}');
    ChatMessage picture({String body = '', bool isSticker = false}) =>
        chatMessage(
          id: 'id',
          senderId: '@a:localhost',
          senderName: 'a',
          body: body,
          content: isSticker
              ? const StickerContent(image)
              : const ImageContent(image),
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
    final message = ChatMessage.fromJson(
      chatMessageJson(
        id: 'image',
        content: {
          'kind': 'image',
          'image': {
            'source': '{"url":"mxc://localhost/i"}',
            'blurhash': 'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
            'width': 640,
            'height': 480,
          },
        },
      ),
    );

    expect(message.image?.blurhash, 'LEHV6nWB2yk8pyo0adR*.7kCMdnj');
    expect(message.image?.width, 640);
    expect(message.image?.height, 480);
    expect(message.content, isA<ImageContent>());
  });

  test('decodes whether the message mentions the user', () {
    final message = ChatMessage.fromJson(
      chatMessageJson(id: 'mention', body: 'hi me', isHighlighted: true),
    );

    expect(message.isHighlighted, isTrue);
  });

  test('decodes whether the user may react to the message', () {
    final message = ChatMessage.fromJson(
      chatMessageJson(id: 'reactable', body: 'hi', canReact: true),
    );

    expect(message.canReact, isTrue);
  });

  test('decodes MSC4193 media spoiler fields', () {
    final message = ChatMessage.fromJson(
      chatMessageJson(
        id: 'img',
        content: {
          'kind': 'image',
          'image': {'source': '{"url":"mxc://localhost/i"}'},
          'spoiler': {'reason': 'ending of the book'},
        },
      ),
    );

    expect(message.spoiler?.reason, 'ending of the book');
    expect(message.previewText(l10n), 'Image');
  });

  test('decodes media spoiler flags of gallery items', () {
    final item = RoomMediaItem.fromJson({
      'messageId': 'img',
      'imageSource': '{"url":"mxc://localhost/i"}',
      'timestampMillis': 0,
      'isSpoiler': true,
      'isMe': false,
    });
    expect(item.isSpoiler, isTrue);
  });

  group('a deleted message', () {
    ChatMessage deleted({
      required ChatRedaction redaction,
      bool isMe = false,
    }) => chatMessage(
      id: 'deleted',
      senderId: isMe ? '@me:localhost' : '@bob:localhost',
      senderName: isMe ? 'Me' : 'Bob',
      isMe: isMe,
      content: RedactedContent(redaction),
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
      final message = ChatMessage.fromJson(
        chatMessageJson(
          id: 'deleted',
          eventId: r'$deleted',
          content: {
            'kind': 'redacted',
            'redaction': {
              'redactedById': '@carol:localhost',
              'redactedByName': 'Carol',
              'isRedactedByMe': false,
              'reason': 'Spam',
            },
          },
          senderName: 'Bob',
        ),
      );

      expect(message.isDeleted, isTrue);
      expect(message.isSystem, isTrue);
      final redaction = (message.content as RedactedContent).redaction;
      expect(redaction.redactedById, '@carol:localhost');
      expect(redaction.reason, 'Spam');
    });
  });
}
