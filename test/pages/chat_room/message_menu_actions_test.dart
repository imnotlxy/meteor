import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';

import '../../support/builders.dart';

ChatMessage _message({
  String body = 'hello',
  String? eventId = r'$event',
  bool isMe = false,
  bool canEdit = false,
  bool canDelete = false,
  bool canForward = true,
  bool canPin = false,
  bool isPinned = false,
  MessageContent content = TextContent.text,
  ChatMessageSendState? sendState,
}) => chatMessage(
  id: 'id',
  eventId: eventId,
  senderId: '@l62_b:localhost',
  senderName: 'l62_b',
  body: body,
  isMe: isMe,
  canEdit: canEdit,
  canDelete: canDelete,
  canForward: canForward,
  canPin: canPin,
  isPinned: isPinned,
  content: content,
  sendState: sendState,
);

MessageMenuActions _actionsFor(
  ChatMessage message, {
  bool canReplyInThread = true,
  bool canTranscribe = false,
  bool canReplyPrivately = false,
  bool canCopyImages = false,
  bool canViewSource = false,
}) => MessageMenuActions.forMessage(
  message,
  canReplyInThread: canReplyInThread,
  canTranscribe: canTranscribe,
  canReplyPrivately: canReplyPrivately,
  canCopyImages: canCopyImages,
  canViewSource: canViewSource,
);

List<MessageMenuAction> _all(MessageMenuActions actions) => [
  ...actions.primary,
  ...actions.more,
];

const _image = ChatImage(source: '{"url":"mxc://localhost/photo"}');

const _joined = RoomEventContent(
  RoomEvent(kind: RoomEventKind.memberJoined, senderName: 'l62_b'),
);

void main() {
  test('own text message keeps frequent actions at the top level', () {
    final actions = _actionsFor(
      _message(isMe: true, canEdit: true, canDelete: true, canPin: true),
    );

    expect(actions.primary, [
      MessageMenuAction.reply,
      MessageMenuAction.replyInThread,
      MessageMenuAction.edit,
      MessageMenuAction.copy,
      MessageMenuAction.forward,
      MessageMenuAction.select,
      MessageMenuAction.delete,
    ]);
    expect(actions.more, [
      MessageMenuAction.selectText,
      MessageMenuAction.copyLink,
      MessageMenuAction.pin,
    ]);
  });

  test("someone else's message can be reported, pinned one unpinned", () {
    final actions = _actionsFor(
      _message(canPin: true, isPinned: true),
      canReplyInThread: false,
    );

    expect(actions.primary, [
      MessageMenuAction.reply,
      MessageMenuAction.copy,
      MessageMenuAction.forward,
      MessageMenuAction.select,
    ]);
    expect(actions.more, [
      MessageMenuAction.selectText,
      MessageMenuAction.copyLink,
      MessageMenuAction.unpin,
      MessageMenuAction.report,
    ]);
  });

  test('stickers and voice messages surface their own action', () {
    final sticker = _actionsFor(
      _message(
        body: 'cat',
        content: const StickerContent(
          ChatImage(source: '{"url":"mxc://localhost/cat"}'),
        ),
      ),
    );
    expect(sticker.primary, contains(MessageMenuAction.addToMyStickers));
    expect(sticker.primary, isNot(contains(MessageMenuAction.copy)));
    expect(sticker.more, isNot(contains(MessageMenuAction.selectText)));

    final voice = _actionsFor(
      _message(
        body: '',
        content: const AudioContent(
          ChatAudio(source: '{"url":"mxc://localhost/a"}', fileName: 'a.ogg'),
        ),
      ),
      canTranscribe: true,
    );
    expect(voice.primary, contains(MessageMenuAction.transcribeAudio));
    expect(voice.primary, isNot(contains(MessageMenuAction.copy)));
  });

  test('a local echo offers no event-based actions', () {
    final actions = _actionsFor(
      _message(
        eventId: null,
        isMe: true,
        canForward: false,
        sendState: ChatMessageSendState.sending,
      ),
    );

    expect(actions.primary, [MessageMenuAction.copy]);
    expect(actions.more, [MessageMenuAction.selectText]);
  });

  test('images can be saved and copied right from the menu', () {
    final actions = _actionsFor(
      _message(body: '', content: const ImageContent(_image)),
      canCopyImages: true,
    );

    expect(actions.primary, [
      MessageMenuAction.reply,
      MessageMenuAction.replyInThread,
      MessageMenuAction.saveImage,
      MessageMenuAction.copyImage,
      MessageMenuAction.forward,
      MessageMenuAction.select,
    ]);
  });

  test('an image can become a sticker, from behind "more"', () {
    const encrypted = ChatImage(
      source: '{"file":{"url":"mxc://localhost/secret"}}',
    );
    for (final image in [_image, encrypted]) {
      final actions = _actionsFor(
        _message(body: '', content: ImageContent(image)),
      );

      expect(
        actions.primary,
        isNot(contains(MessageMenuAction.addToMyStickers)),
      );
      expect(actions.more, contains(MessageMenuAction.addToMyStickers));
    }
  });

  test('an encrypted sticker can be added to my stickers too', () {
    final actions = _actionsFor(
      _message(
        body: 'cat',
        content: const StickerContent(
          ChatImage(source: '{"file":{"url":"mxc://localhost/secret"}}'),
        ),
      ),
    );

    expect(actions.primary, contains(MessageMenuAction.addToMyStickers));
    expect(actions.more, isNot(contains(MessageMenuAction.addToMyStickers)));
  });

  test('copying an image is left out where the clipboard takes no images', () {
    final actions = _actionsFor(
      _message(body: '', content: const ImageContent(_image)),
    );

    expect(actions.primary, contains(MessageMenuAction.saveImage));
    expect(_all(actions), isNot(contains(MessageMenuAction.copyImage)));
  });

  test('stickers keep saving and copying behind "more"', () {
    final actions = _actionsFor(
      _message(body: 'cat', content: const StickerContent(_image)),
      canCopyImages: true,
    );

    expect(actions.primary, isNot(contains(MessageMenuAction.saveImage)));
    expect(
      actions.more,
      containsAllInOrder([
        MessageMenuAction.saveImage,
        MessageMenuAction.copyImage,
      ]),
    );
  });

  test('an image still being sent cannot be saved or copied yet', () {
    final actions = _actionsFor(
      _message(
        body: '',
        content: const ImageContent(_image),
        eventId: null,
        isMe: true,
        canForward: false,
        sendState: ChatMessageSendState.sending,
      ),
      canCopyImages: true,
    );

    expect(_all(actions), isNot(contains(MessageMenuAction.saveImage)));
    expect(_all(actions), isNot(contains(MessageMenuAction.copyImage)));
    expect(_all(actions), isNot(contains(MessageMenuAction.addToMyStickers)));
  });

  test("someone else's message in a group can be answered privately", () {
    final actions = _actionsFor(_message(), canReplyPrivately: true);

    expect(actions.more.first, MessageMenuAction.replyPrivately);
    expect(actions.primary, isNot(contains(MessageMenuAction.replyPrivately)));
  });

  test('no private reply in direct chats, to own or to system messages', () {
    expect(
      _all(_actionsFor(_message(), canReplyPrivately: false)),
      isNot(contains(MessageMenuAction.replyPrivately)),
    );
    expect(
      _all(_actionsFor(_message(isMe: true), canReplyPrivately: true)),
      isNot(contains(MessageMenuAction.replyPrivately)),
    );
    expect(
      _all(_actionsFor(_message(content: _joined), canReplyPrivately: true)),
      isNot(contains(MessageMenuAction.replyPrivately)),
    );
  });

  group('view source', () {
    test('is not offered without developer options', () {
      for (final message in [
        _message(),
        _message(isMe: true, canEdit: true, canDelete: true),
        _message(content: _joined),
      ]) {
        expect(
          _all(_actionsFor(message)),
          isNot(contains(MessageMenuAction.viewSource)),
        );
      }
    });

    test('comes last behind "more" with developer options', () {
      final actions = _actionsFor(_message(), canViewSource: true);

      expect(actions.more.last, MessageMenuAction.viewSource);
      expect(actions.primary, isNot(contains(MessageMenuAction.viewSource)));
    });

    test('is offered for system events too', () {
      final actions = _actionsFor(
        _message(content: _joined),
        canViewSource: true,
      );

      expect(actions.more, contains(MessageMenuAction.viewSource));
    });

    test('is not offered before the server has the event', () {
      for (final message in [
        _message(eventId: null),
        _message(sendState: ChatMessageSendState.sending),
      ]) {
        expect(
          _all(_actionsFor(message, canViewSource: true)),
          isNot(contains(MessageMenuAction.viewSource)),
        );
      }
    });
  });
}
