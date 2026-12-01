import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/mention_suggestion.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

import '../../support/builders.dart';
import '../../support/chat_room_parts.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

const _roomId = '!composer:localhost';

ChatMessage _message(int index, {bool isMe = false}) => chatMessage(
  id: 'm$index',
  eventId: '\$m$index',
  senderId: isMe ? '@me:localhost' : '@ann:localhost',
  senderName: isMe ? 'Me' : 'Ann',
  body: 'message $index',
  isMe: isMe,
  canEdit: isMe,
  timestamp: DateTime(2026, 11, 20, 10, index),
);

Map<String, Object?> _member(String name) => {
  'userId': '@${name.toLowerCase()}:localhost',
  'displayName': name,
  'avatarUrl': null,
  'membership': 'joined',
  'role': 'user',
  'isCurrentUser': false,
  'powerLevel': 0,
  'canKick': false,
  'canBan': false,
  'canUnban': false,
  'canChangePowerLevel': false,
  'verification': 'unknown',
};

const _sticker = ImagePackImage(
  shortcode: 'wave',
  url: 'mxc://localhost/wave',
  isSticker: true,
);

/// The composer writes, replies, edits and sends with no page around it.
/// What it takes from the page's surroundings (the user's settings, the
/// words for what it cannot name itself) comes from the stand-in.
void main() {
  late FakeNative native;
  late FakeChatRoomEffects effects;

  setUp(() {
    native = FakeNative(
      responses: {
        ...chatRoomResponses,
        'image_packs': <Object>[],
        'room_members': {
          'members': [_member('Ann'), _member('Bob')],
          'canChangePowerLevels': false,
          'maxGrantablePowerLevel': 0,
          'defaultPowerLevel': 0,
          'canNotifyRoom': true,
        },
      },
    );
    MeteorNative.instanceForTesting = native;
    effects = FakeChatRoomEffects();
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  Future<ChatRoomParts> open(
    WidgetTester tester, {
    bool disposesAtEnd = true,
  }) async {
    final parts = openChatRoomParts(
      effects: effects,
      roomId: _roomId,
      live: FakeTimeline(
        messages: [_message(0), _message(1, isMe: true), _message(2)],
      ),
      disposesAtEnd: disposesAtEnd,
    );
    await tester.pump();
    return parts;
  }

  void type(ChatRoomParts parts, String text) {
    parts.composer.textController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  group('sending', () {
    testChatRoomParts('queues what was written and empties the composer', (
      tester,
    ) async {
      final parts = await open(tester);
      type(parts, 'hello');

      parts.composer.submit();
      await tester.pump();

      final sent = native.argsOf('send_message').single;
      expect(sent['roomId'], _roomId);
      expect(sent['body'], 'hello');
      expect(sent['replyToEventId'], isNull);
      expect(parts.composer.textController.text, isEmpty);
      expect(parts.composer.sendFailure, isNull);
    });

    testChatRoomParts('nothing, when nothing is written', (tester) async {
      final parts = await open(tester);
      type(parts, '   ');

      parts.composer.submit();
      await tester.pump();

      expect(native.argsOf('send_message'), isEmpty);
    });

    testChatRoomParts('replies to the message replied to, which ends the '
        'reply', (tester) async {
      final parts = await open(tester);
      parts.composer.replyTo(_message(0));
      type(parts, 'yes');

      parts.composer.submit();
      await tester.pump();

      expect(native.argsOf('send_message').single['replyToEventId'], r'$m0');
      expect(parts.composer.replyingToMessage, isNull);
    });

    testChatRoomParts('follows the user\'s setting for Markdown as it is '
        'when sending', (tester) async {
      final parts = await open(tester);

      effects.treatsMessagesAsMarkdown = false;
      type(parts, '**bold**');
      parts.composer.submit();
      await tester.pump();
      expect(native.argsOf('send_message').last['formattedBody'], isNull);

      effects.treatsMessagesAsMarkdown = true;
      type(parts, '**bold**');
      parts.composer.submit();
      await tester.pump();
      expect(
        native.argsOf('send_message').last['formattedBody'],
        contains('<strong>bold</strong>'),
      );
    });

    testChatRoomParts('that the hub refused gives the text back and says '
        'why beside the composer, until the text changes', (tester) async {
      final parts = await open(tester);
      native.responses['send_message'] = commandFailure('offline');
      var notified = 0;
      type(parts, 'hello');
      parts.composer.addListener(() => notified++);

      parts.composer.submit();
      await tester.pump();

      expect(parts.composer.textController.text, 'hello');
      expect(parts.composer.sendFailure, 'send failed: offline');
      expect(notified, greaterThan(0));
      expect(effects.failures, isEmpty);

      type(parts, 'hello again');
      expect(parts.composer.sendFailure, isNull);
    });

    testChatRoomParts('a failure is not shown by parts that are gone', (
      tester,
    ) async {
      final parts = await open(tester, disposesAtEnd: false);
      native
        ..responses['send_message'] = commandFailure('offline')
        ..gates['send_message'] = Completer();
      type(parts, 'hello');
      parts.composer.submit();
      await tester.pump();

      parts.dispose(keepTimelineOpen: false);
      native.gates['send_message']!.complete();
      await tester.pump();

      expect(tester.takeException(), isNull);
    });
  });

  group('replying', () {
    testChatRoomParts('shows the message replied to until cancelled', (
      tester,
    ) async {
      final parts = await open(tester);
      var notified = 0;
      parts.composer.addListener(() => notified++);

      parts.composer.replyTo(_message(0));
      expect(parts.composer.replyingToMessage?.id, 'm0');
      expect(notified, greaterThan(0));

      parts.composer.cancelReply();
      expect(parts.composer.replyingToMessage, isNull);
    });

    testChatRoomParts('to a part of a message starts with a quote of it', (
      tester,
    ) async {
      final parts = await open(tester);
      type(parts, 'my answer');

      parts.composer.replyTo(_message(0), quotedText: 'sage 0');

      final text = parts.composer.textController.text;
      expect(text, contains('sage 0'));
      expect(text, endsWith('my answer'));
      expect(text.indexOf('sage 0'), lessThan(text.indexOf('my answer')));
    });

    testChatRoomParts('ends once media went out as the reply, unless '
        'another message is replied to by then', (tester) async {
      final parts = await open(tester);
      parts.composer.replyTo(_message(0));

      parts.composer.endReplyAfterSending(r'$m2');
      expect(parts.composer.replyingToMessage?.id, 'm0');

      parts.composer.endReplyAfterSending(r'$m0');
      expect(parts.composer.replyingToMessage, isNull);
    });
  });

  group('editing', () {
    testChatRoomParts('loads the message, and sends the change to it', (
      tester,
    ) async {
      final parts = await open(tester);

      parts.composer.edit(_message(1, isMe: true));
      await tester.pump();
      expect(parts.composer.editingMessage?.id, 'm1');
      expect(parts.composer.textController.text, 'message 1');

      type(parts, 'message one');
      parts.composer.submit();
      await tester.pump();

      final edit = native.argsOf('edit_message').single;
      expect(edit['eventId'], r'$m1');
      expect(edit['body'], 'message one');
      expect(native.argsOf('send_message'), isEmpty);
      expect(parts.composer.editingMessage, isNull);
      expect(parts.composer.textController.text, isEmpty);
    });

    testChatRoomParts('sends nothing for a message left as it was', (
      tester,
    ) async {
      final parts = await open(tester);
      parts.composer.edit(_message(1, isMe: true));
      await tester.pump();

      parts.composer.submit();
      await tester.pump();

      expect(native.argsOf('edit_message'), isEmpty);
      expect(parts.composer.editingMessage, isNull);
    });

    testChatRoomParts('sets what was being written aside and brings it '
        'back when cancelled', (tester) async {
      final parts = await open(tester);
      type(parts, 'half a sentence');

      parts.composer.edit(_message(1, isMe: true));
      await tester.pump();
      expect(parts.composer.textController.text, 'message 1');

      parts.composer.cancelEdit();
      await tester.pump();
      expect(parts.composer.editingMessage, isNull);
      expect(parts.composer.textController.text, 'half a sentence');
    });

    testChatRoomParts('is not offered for a message of someone else', (
      tester,
    ) async {
      final parts = await open(tester);

      parts.composer.edit(_message(0));
      await tester.pump();

      expect(parts.composer.editingMessage, isNull);
    });

    testChatRoomParts('a change the hub refused says so as an edit', (
      tester,
    ) async {
      final parts = await open(tester);
      native.responses['edit_message'] = commandFailure('offline');
      parts.composer.edit(_message(1, isMe: true));
      await tester.pump();
      type(parts, 'message one');

      parts.composer.submit();
      await tester.pump();

      expect(parts.composer.sendFailure, 'edit failed: offline');
    });
  });

  group('mentioning', () {
    testChatRoomParts('loads the members under an @ and suggests those '
        'that match, and the room where the user may notify it', (
      tester,
    ) async {
      final parts = await open(tester);

      type(parts, 'hi @');
      await tester.pump();

      expect(native.argsOf('room_members'), hasLength(1));
      final suggestions = parts.composer.mentions.suggestions;
      expect(suggestions.first, isA<RoomMentionSuggestion>());
      expect(
        [
          for (final suggestion
              in suggestions.whereType<MemberMentionSuggestion>())
            suggestion.member.displayName,
        ],
        ['Ann', 'Bob'],
      );

      type(parts, 'hi @bo');
      expect(
        [
          for (final suggestion
              in parts.composer.mentions.suggestions
                  .whereType<MemberMentionSuggestion>())
            suggestion.member.displayName,
        ],
        ['Bob'],
      );
    });

    testChatRoomParts('a picked member is written out and mentioned in what '
        'is sent', (tester) async {
      final parts = await open(tester);
      type(parts, 'hi @bo');
      await tester.pump();

      parts.composer.selectMention(
        parts.composer.mentions.suggestions
            .whereType<MemberMentionSuggestion>()
            .single,
      );
      expect(parts.composer.textController.text, 'hi @Bob ');
      expect(parts.composer.mentions.query, isNull);

      parts.composer.submit();
      await tester.pump();
      expect(native.argsOf('send_message').single['mentions'], [
        '@bob:localhost',
      ]);
    });

    testChatRoomParts('the sender of a message adds them to what is written', (
      tester,
    ) async {
      final parts = await open(tester);
      type(parts, 'thanks');

      parts.composer.mentionSender(_message(0));

      expect(parts.composer.textController.text, 'thanks @Ann ');
    });
  });

  group('stickers and emoticons', () {
    testChatRoomParts('a picked sticker is sent as a reply and ends the '
        'reply', (tester) async {
      final parts = await open(tester);
      parts.composer.replyTo(_message(0));
      effects.imagePackSelection = const ImagePackSelection(
        image: _sticker,
        tab: ImagePackPickerTab.stickers,
      );

      await parts.composer.openImagePackPicker();
      await tester.pump();

      expect(effects.couldSendStickers, isTrue);
      final sent = native.argsOf('send_sticker').single;
      expect(sent['replyToEventId'], r'$m0');
      expect(parts.composer.replyingToMessage, isNull);
      expect(effects.failures, isEmpty);
    });

    testChatRoomParts('a sticker that could not be queued is told of, as '
        'it leaves nothing to see', (tester) async {
      final parts = await open(tester);
      native.responses['send_sticker'] = commandFailure('offline');
      effects.imagePackSelection = const ImagePackSelection(
        image: _sticker,
        tab: ImagePackPickerTab.stickers,
      );

      await parts.composer.openImagePackPicker();
      await tester.pump();

      final failure = effects.failures.single;
      expect(failure.failure, RoomFailure.sendSticker);
      expect(failure.failure.visibility.name, 'essential');
      expect(failure.error?.details, 'offline');
    });

    testChatRoomParts('a picked emoticon is written as its shortcode, and '
        'no sticker can be sent into an edit', (tester) async {
      final parts = await open(tester);
      parts.composer.edit(_message(1, isMe: true));
      await tester.pump();
      effects.imagePackSelection = const ImagePackSelection(
        image: ImagePackImage(
          shortcode: 'blob',
          url: 'mxc://localhost/blob',
          isSticker: false,
        ),
        tab: ImagePackPickerTab.emoticons,
      );

      await parts.composer.openImagePackPicker();

      expect(effects.couldSendStickers, isFalse);
      expect(parts.composer.textController.text, 'message 1 :blob:');
      expect(native.argsOf('send_sticker'), isEmpty);
    });

    testChatRoomParts('nothing is picked once the parts are gone', (
      tester,
    ) async {
      final parts = await open(tester, disposesAtEnd: false);
      effects.imagePackSelection = const ImagePackSelection(
        image: _sticker,
        tab: ImagePackPickerTab.stickers,
      );
      final picking = parts.composer.openImagePackPicker();

      parts.dispose(keepTimelineOpen: false);
      await picking;

      expect(native.argsOf('send_sticker'), isEmpty);
    });
  });

  group('the page around it', () {
    testChatRoomParts('formats through the page, which may have to ask for '
        'a link', (tester) async {
      final parts = await open(tester);

      await parts.composer.applyFormat(FormatAction.link);

      expect(effects.appliedFormats, [FormatAction.link]);
      final request = effects.formatRequests.single;
      expect(request.controller, same(parts.composer.textController));
      expect(request.focusNode, same(parts.composer.inputFocusNode));
    });

    testChatRoomParts('asks the page what a key means, and sends on the '
        'one the user set for sending', (tester) async {
      final parts = await open(tester);
      final focusNode = parts.composer.inputFocusNode;
      const enter = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.enter,
        logicalKey: LogicalKeyboardKey.enter,
        timeStamp: Duration.zero,
      );

      type(parts, 'first');
      effects.enterAction = MessageEnterAction.newLine;
      expect(focusNode.onKeyEvent!(focusNode, enter), KeyEventResult.ignored);
      await tester.idle();
      expect(effects.enterEvents, [enter]);
      expect(native.argsOf('send_message'), isEmpty);

      effects.enterAction = MessageEnterAction.send;
      expect(focusNode.onKeyEvent!(focusNode, enter), KeyEventResult.handled);
      await tester.idle();
      expect(effects.enterEvents, [enter, enter]);
      expect(native.argsOf('send_message').single['body'], 'first');
    });

    testChatRoomParts('a draft that answers a message not loaded names it '
        'in the page\'s words until the room tells what it is', (tester) async {
      final preview = Completer<void>();
      native.responses['load_composer_draft'] = (Map<String, Object?> args) =>
          args['slot'] == 'message'
          ? {
              'plainText': 'half an answer',
              'htmlText': null,
              'target': {'kind': 'reply', 'eventId': r'$old'},
            }
          : null;
      native.responses['room_event_preview'] = {
        'eventId': r'$old',
        'senderId': '@ann:localhost',
        'senderName': 'Ann',
        'senderAvatarUrl': null,
        'preview': {'type': 'text', 'body': 'waves', 'isEmote': true},
        'timestampMillis': 0,
      };
      native.gates['room_event_preview'] = preview;

      final parts = await open(tester);
      await tester.idle();

      expect(parts.composer.textController.text, 'half an answer');
      expect(parts.composer.replyingToMessage?.eventId, r'$old');
      expect(parts.composer.replyingToMessage?.senderName, 'Someone');
      expect(parts.composer.replyingToMessage?.body, 'Message not loaded');
      expect(effects.describedPreviews, isEmpty);

      preview.complete();
      await tester.idle();

      expect(effects.describedPreviews.single.isEmote, isTrue);
      expect(parts.composer.replyingToMessage?.senderName, 'Ann');
      expect(parts.composer.replyingToMessage?.body, 'preview');
    });

    testChatRoomParts('typing tells the room unless the user turned that '
        'off', (tester) async {
      final parts = await open(tester);

      parts.composer.didChangeDependencies(sendsTypingNotifications: false);
      type(parts, 'a');
      await tester.pump(const Duration(seconds: 1));
      expect(native.argsOf('send_typing_notice'), isEmpty);

      parts.composer.didChangeDependencies(sendsTypingNotifications: true);
      type(parts, 'ab');
      await tester.pump(const Duration(seconds: 1));
      expect(native.argsOf('send_typing_notice'), isNotEmpty);
    });
  });
}
