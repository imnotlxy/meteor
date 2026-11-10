import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/push/push_notification_content.dart';

final en = lookupAppLocalizations(const Locale('en'));
final zh = lookupAppLocalizations(
  const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
);

Map<String, Object?> _eventJson(
  String kind, {
  String senderName = 'Alice',
  bool senderIsMe = false,
  String? targetName,
  bool targetIsMe = false,
  String? value,
  String? previousValue,
}) => {
  'kind': kind,
  'senderName': senderName,
  'senderIsMe': senderIsMe,
  'targetName': targetName,
  'targetIsMe': targetIsMe,
  'value': value,
  'previousValue': previousValue,
};

RoomEvent _event(
  String kind, {
  String senderName = 'Alice',
  bool senderIsMe = false,
  String? targetName,
  bool targetIsMe = false,
  String? value,
  String? previousValue,
}) => RoomEvent.fromJson(
  _eventJson(
    kind,
    senderName: senderName,
    senderIsMe: senderIsMe,
    targetName: targetName,
    targetIsMe: targetIsMe,
    value: value,
    previousValue: previousValue,
  ),
);

void main() {
  group('RoomEvent.describe', () {
    test('words membership changes after the member', () {
      final left = _event('memberLeft', targetName: 'Alice');
      expect(left.describe(en), 'Alice left the room');
      expect(left.describe(zh), 'Alice 离开了房间');

      final youJoined = _event(
        'memberJoined',
        senderIsMe: true,
        targetName: 'Me',
        targetIsMe: true,
      );
      expect(youJoined.describe(en), 'You joined the room');
      expect(youJoined.describe(zh), '你加入了房间');
    });

    test('names both sides of a kick from the reader perspective', () {
      final kicked = _event('memberKicked', targetName: 'Bob');
      expect(kicked.describe(en), 'Alice removed Bob from the room');
      expect(kicked.describe(zh), 'Alice 将 Bob 移出了房间');

      final kickedYou = _event(
        'memberKicked',
        targetName: 'Me',
        targetIsMe: true,
      );
      expect(kickedYou.describe(en), 'Alice removed you from the room');
      expect(kickedYou.describe(zh), 'Alice 将你移出了房间');

      final youInvited = _event(
        'memberInvited',
        senderIsMe: true,
        targetName: 'Bob',
      );
      expect(youInvited.describe(en), 'You invited Bob');
      expect(youInvited.describe(zh), '你邀请了 Bob');
    });

    test('uses the previous display name as the subject of a rename', () {
      final renamed = _event(
        'displayNameChanged',
        senderName: 'Alicia',
        value: 'Alicia',
        previousValue: 'Alice',
      );
      expect(
        renamed.describe(en),
        'Alice changed their display name to Alicia',
      );
      expect(renamed.describe(zh), 'Alice 将昵称改为 Alicia');

      final youRenamed = _event(
        'displayNameChanged',
        senderIsMe: true,
        value: 'Me',
      );
      expect(youRenamed.describe(en), 'You changed your display name to Me');
      expect(youRenamed.describe(zh), '你将昵称改为 Me');
    });

    test('words room state changes', () {
      expect(
        _event('roomNameChanged', value: 'Lobby').describe(zh),
        'Alice 将房间名称改为 Lobby',
      );
      expect(_event('messagePinned').describe(en), 'Alice pinned a message');
      expect(
        _event('encryptionEnabled', senderIsMe: true).describe(zh),
        '你启用了端到端加密',
      );
    });

    test('falls back to a generic line for kinds it does not know', () {
      final event = _event('roomServerAclChanged');
      expect(event.kind, RoomEventKind.unknown);
      expect(event.describe(en), 'Alice updated the room');
      expect(event.describe(zh), 'Alice 更新了房间');
    });
  });

  group('MessagePreview', () {
    test('words attachment and status previews in the current locale', () {
      MessagePreview decode(Map<String, Object?> json) =>
          MessagePreview.fromJson(json);

      expect(decode({'type': 'text', 'body': 'hi'}).describe(zh), 'hi');
      expect(decode({'type': 'voiceMessage'}).describe(zh), '语音消息');
      expect(
        decode({'type': 'file', 'name': 'a.pdf'}).describe(en),
        'File: a.pdf',
      );
      expect(decode({'type': 'unableToDecrypt'}).describe(zh), '无法解密消息');
      expect(decode({'type': 'sending'}).describe(en), 'Sending…');
      expect(decode({'type': 'somethingNew'}).describe(en), 'Message');
    });

    test('words media previews from their caption or kind', () {
      MessagePreview decode(Map<String, Object?> json) =>
          MessagePreview.fromJson(json);
      const thumbnail = {
        'source': '{"url":"mxc://localhost/a"}',
        'thumbnailSource': null,
        'blurhash': null,
        'isSpoiler': true,
      };

      final captioned = decode({
        'type': 'image',
        'caption': 'Sunset',
        'thumbnail': thumbnail,
      });
      expect(captioned.describe(en), 'Sunset');
      expect(captioned.thumbnail?.source, '{"url":"mxc://localhost/a"}');
      expect(captioned.thumbnail?.isSpoiler, isTrue);
      expect(
        decode({'type': 'image', 'caption': null, 'thumbnail': null}).thumbnail,
        isNull,
      );
      expect(decode({'type': 'image', 'caption': null}).describe(zh), '图片');
      expect(decode({'type': 'video', 'caption': null}).describe(en), 'Video');
      expect(decode({'type': 'video', 'caption': null}).describe(zh), '视频');
      expect(
        decode({'type': 'sticker', 'body': '😺', 'thumbnail': thumbnail})
            .describe(en),
        '😺 Sticker',
      );
      expect(decode({'type': 'sticker', 'body': null}).describe(zh), '贴纸');
    });

    test('beside a thumbnail, keeps only the caption and names the kind for '
        'screen readers', () {
      expect(
        const MessagePreview(
          type: MessagePreviewType.image,
          caption: 'Sunset',
        ).captionBesideThumbnail,
        'Sunset',
      );
      expect(
        const MessagePreview(type: MessagePreviewType.video)
            .captionBesideThumbnail,
        isNull,
      );
      expect(
        const MessagePreview(
          type: MessagePreviewType.sticker,
          body: '😺',
        ).captionBesideThumbnail,
        '😺',
      );
      expect(
        const MessagePreview(type: MessagePreviewType.image).mediaLabel(zh),
        '图片',
      );
      expect(
        const MessagePreview(type: MessagePreviewType.video).mediaLabel(en),
        'Video',
      );
      expect(
        const MessagePreview(type: MessagePreviewType.sticker).mediaLabel(zh),
        '贴纸',
      );
      expect(const MessagePreview.text('hi').mediaLabel(en), isNull);
    });

    test('decodes custom emoticon spans of a text preview', () {
      final preview = MessagePreview.fromJson({
        'type': 'text',
        'body': 'Party :party:',
        'spans': [
          {'type': 'text', 'text': 'Party '},
          {
            'type': 'emoticon',
            'url': 'mxc://localhost/party',
            'shortcode': ':party:',
          },
        ],
      });

      expect(preview.describe(en), 'Party :party:');
      expect(preview.spans.map((span) => span.text), ['Party ', ':party:']);
      expect(preview.spans.map((span) => span.emoticonUrl), [
        null,
        'mxc://localhost/party',
      ]);
      expect(
        MessagePreview.fromJson({'type': 'text', 'body': 'hi'}).spans,
        isEmpty,
      );
    });

    test('decodes a room list preview of a room event', () {
      final brief = RoomMessageBrief.fromJson({
        'preview': {
          'type': 'roomEvent',
          'event': _eventJson('memberLeft', targetName: 'Bob'),
        },
        'timestampMillis': 0,
        'senderId': '@bob:localhost',
        'senderName': 'Bob',
        'isOwnMessage': false,
        'isSystem': true,
        'isMention': false,
        'isReplacement': false,
      });

      expect(brief.preview.isRoomEvent, isTrue);
      expect(brief.preview.describe(zh), 'Bob 离开了房间');
      expect(brief.senderLabel(zh), isNull);
    });
  });

  test('timeline messages word room events and decryption failures', () {
    final system = ChatMessage(
      id: 'system',
      senderId: '@alice:localhost',
      senderName: 'Alice',
      body: '',
      content: RoomEventContent(_event('memberJoined', targetName: 'Alice')),
      timestamp: DateTime(2026),
    );
    expect(system.displayBody(zh), 'Alice 加入了房间');
    expect(system.previewText(en), 'Alice joined the room');

    final undecryptable = ChatMessage(
      id: 'utd',
      senderId: '@alice:localhost',
      senderName: 'Alice',
      body: '',
      content: const UndecryptableContent(),
      timestamp: DateTime(2026),
    );
    expect(undecryptable.displayBody(zh), '无法解密消息');
  });

  test('push notifications do not prefix room events with the sender', () {
    PushNotificationContent content(Map<String, Object?> preview) =>
        PushNotificationContent.fromJson({
          'status': 'event',
          'roomId': '!room:localhost',
          'eventId': r'$event',
          'roomName': 'Lobby',
          'isDirect': false,
          'senderId': '@alice:localhost',
          'senderName': 'Alice',
          'preview': preview,
          'isMention': false,
          'isNoisy': true,
          'awaitingKey': false,
        });

    expect(
      content({
        'type': 'roomEvent',
        'event': _eventJson('memberInvited', targetName: 'Bob'),
      }).displayBody(zh),
      'Alice 邀请了 Bob',
    );
    expect(
      content({'type': 'image'}).displayBody(en),
      en.notificationSenderBody('Alice', 'Image'),
    );
  });

  test('emotes name their sender in front, in direct chats too', () {
    PushNotificationContent content({required bool isDirect}) =>
        PushNotificationContent.fromJson({
          'status': 'event',
          'roomId': '!room:localhost',
          'eventId': r'$event',
          'roomName': isDirect ? 'Alice' : 'Lobby',
          'isDirect': isDirect,
          'senderId': '@alice:localhost',
          'senderName': 'Alice',
          'preview': {'type': 'text', 'body': 'waves', 'isEmote': true},
          'isMention': false,
          'isNoisy': true,
          'awaitingKey': false,
        });

    expect(content(isDirect: false).displayBody(en), '* Alice waves');
    expect(content(isDirect: true).displayBody(zh), '* Alice waves');

    final emote = MessagePreview.fromJson({
      'type': 'text',
      'body': 'waves',
      'isEmote': true,
    });
    expect(emote.describe(en), 'waves');
    expect(emote.describeBy(en, 'Alice'), '* Alice waves');
    expect(const MessagePreview.text('hi').describeBy(en, 'Alice'), 'hi');

    final message = ChatMessage(
      id: 'e',
      senderId: '@alice:localhost',
      senderName: 'Alice',
      body: '  waves\n hello ',
      content: TextContent.emote,
      timestamp: DateTime(2026),
    );
    expect(message.previewText(en), '* Alice waves hello');
    expect(message.bubbleBody(en), '* Alice   waves\n hello ');
  });

  test('an HTML emote names its sender inside the first paragraph', () {
    ChatMessage emote(String html) => ChatMessage(
      id: 'e',
      senderId: '@alice:localhost',
      senderName: 'A<b>',
      body: 'waves',
      formattedBody: html,
      content: TextContent.emote,
      timestamp: DateTime(2026),
    );
    expect(
      emote('<p>waves</p><p>again</p>').bubbleFormattedBody(en),
      '<p>* A&lt;b&gt; waves</p><p>again</p>',
    );
    expect(
      emote('<b>waves</b>').bubbleFormattedBody(en),
      '* A&lt;b&gt; <b>waves</b>',
    );
  });

  group('a reaction to a message of the user', () {
    MessagePreview reaction({
      String key = '👍',
      String? shortcode,
      Map<String, Object?> message = const {'type': 'text', 'body': 'hello'},
    }) => MessagePreview.fromJson({
      'type': 'reaction',
      'key': key,
      'shortcode': ?shortcode,
      'message': message,
    });

    test('tells what it reacted with to which message', () {
      final preview = reaction();
      expect(preview.type, MessagePreviewType.reaction);
      expect(preview.describe(en), 'Reacted with 👍 to your message "hello"');
      expect(
        preview.describeBy(en, 'Alice'),
        'Alice reacted with 👍 to your message "hello"',
      );
      expect(preview.describe(zh), '用 👍 回应了你的消息“hello”');
      expect(preview.describeBy(zh, 'Alice'), 'Alice 用 👍 回应了你的消息“hello”');
    });

    test('names a message that is no text by its kind', () {
      expect(
        reaction(message: {'type': 'voiceMessage'}).describe(en),
        'Reacted with 👍 to your message "Voice message"',
      );
    });

    test('names a custom image by its shortcode where it has one', () {
      const url = 'mxc://localhost/party';
      final named = reaction(key: url, shortcode: ':party:');
      expect(named.reactionImageUrl, url);
      expect(
        named.describe(en),
        'Reacted with :party: to your message "hello"',
      );
      expect(
        reaction(key: url).describe(en),
        'Reacted with Custom emoji to your message "hello"',
      );
      expect(reaction().reactionImageUrl, isNull);
    });
  });
}
