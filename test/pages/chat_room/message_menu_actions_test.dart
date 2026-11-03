import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';

ChatMessage _message({
  String body = 'hello',
  String? eventId = r'$event',
  bool isMe = false,
  bool isSystem = false,
  bool canEdit = false,
  bool canDelete = false,
  bool canForward = true,
  bool canPin = false,
  bool isPinned = false,
  bool isSticker = false,
  String? imageSource,
  String? audioSource,
  ChatMessageSendState? sendState,
}) => ChatMessage(
  id: 'id',
  eventId: eventId,
  senderId: '@l62_b:localhost',
  senderName: 'l62_b',
  body: body,
  timestamp: DateTime(2026),
  isMe: isMe,
  isSystem: isSystem,
  canEdit: canEdit,
  canDelete: canDelete,
  canForward: canForward,
  canPin: canPin,
  isPinned: isPinned,
  isSticker: isSticker,
  imageSource: imageSource,
  audioSource: audioSource,
  sendState: sendState,
);

MessageMenuActions _actionsFor(
  ChatMessage message, {
  bool canReplyInThread = true,
  bool canTranscribe = false,
  bool canReplyPrivately = false,
  bool canCopyImages = false,
}) => MessageMenuActions.forMessage(
  message,
  canReplyInThread: canReplyInThread,
  canTranscribe: canTranscribe,
  canReplyPrivately: canReplyPrivately,
  canCopyImages: canCopyImages,
);

List<MessageMenuAction> _all(MessageMenuActions actions) => [
  ...actions.primary,
  ...actions.more,
];

const _imageSource = '{"url":"mxc://localhost/photo"}';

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
      MessageMenuAction.delete,
    ]);
    expect(actions.more, [
      MessageMenuAction.selectText,
      MessageMenuAction.copyLink,
      MessageMenuAction.select,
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
    ]);
    expect(actions.more, [
      MessageMenuAction.selectText,
      MessageMenuAction.copyLink,
      MessageMenuAction.select,
      MessageMenuAction.unpin,
      MessageMenuAction.report,
    ]);
  });

  test('stickers and voice messages surface their own action', () {
    final sticker = _actionsFor(
      _message(
        body: 'cat',
        isSticker: true,
        imageSource: '{"url":"mxc://localhost/cat"}',
      ),
    );
    expect(sticker.primary, contains(MessageMenuAction.addToMyStickers));
    expect(sticker.primary, isNot(contains(MessageMenuAction.copy)));
    expect(sticker.more, isNot(contains(MessageMenuAction.selectText)));

    final voice = _actionsFor(
      _message(body: '', audioSource: '{"url":"mxc://localhost/a"}'),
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
      _message(body: '', imageSource: _imageSource),
      canCopyImages: true,
    );

    expect(actions.primary, [
      MessageMenuAction.reply,
      MessageMenuAction.replyInThread,
      MessageMenuAction.saveImage,
      MessageMenuAction.copyImage,
      MessageMenuAction.forward,
    ]);
  });

  test('copying an image is left out where the clipboard takes no images', () {
    final actions = _actionsFor(_message(body: '', imageSource: _imageSource));

    expect(actions.primary, contains(MessageMenuAction.saveImage));
    expect(_all(actions), isNot(contains(MessageMenuAction.copyImage)));
  });

  test('stickers keep saving and copying behind "more"', () {
    final actions = _actionsFor(
      _message(body: 'cat', isSticker: true, imageSource: _imageSource),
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
        imageSource: _imageSource,
        eventId: null,
        isMe: true,
        canForward: false,
        sendState: ChatMessageSendState.sending,
      ),
      canCopyImages: true,
    );

    expect(_all(actions), isNot(contains(MessageMenuAction.saveImage)));
    expect(_all(actions), isNot(contains(MessageMenuAction.copyImage)));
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
      _all(_actionsFor(_message(isSystem: true), canReplyPrivately: true)),
      isNot(contains(MessageMenuAction.replyPrivately)),
    );
  });
}
