import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';

/// Actions offered by a message's context menu.
enum MessageMenuAction {
  reply,
  replyInThread,
  replyPrivately,
  edit,
  copy,
  saveImage,
  copyImage,
  copyLink,
  viewEditHistory,
  forward,
  addToMyStickers,
  transcribeAudio,
  delete,
  selectText,
  select,
  pin,
  unpin,
  report,
  viewSource,
}

/// The actions a message's context menu shows directly, and the less frequent
/// ones that go behind "more".
class MessageMenuActions {
  final List<MessageMenuAction> primary;
  final List<MessageMenuAction> more;

  const MessageMenuActions({required this.primary, required this.more});

  /// Sticker and audio actions stay at the top level because they are the
  /// main thing to do with those messages, which have nothing to copy. Saving
  /// and copying a picture is too, for images; a sticker is mostly a
  /// reaction, so those go behind "more" there. Turning a picture into a
  /// sticker is the rare thing to do with one, so it is behind "more" too.
  ///
  /// [canReplyPrivately] is false in direct chats, where the room already is
  /// the private one, [canCopyImages] on platforms without an image
  /// clipboard, and [canViewSource] unless the developer options are on.
  factory MessageMenuActions.forMessage(
    ChatMessage message, {
    required bool canReplyInThread,
    required bool canTranscribe,
    required bool canReplyPrivately,
    required bool canCopyImages,
    bool canViewSource = false,
  }) {
    final hasEvent = message.eventId != null;
    final isSent = hasEvent && message.sendState == null;
    final hasCopyableText = message.body.isNotEmpty && !message.isSticker;
    final hasSavableImage = isSent && message.image != null;
    final imageActions = [
      if (hasSavableImage) MessageMenuAction.saveImage,
      if (hasSavableImage && canCopyImages) MessageMenuAction.copyImage,
    ];
    return MessageMenuActions(
      primary: [
        if (hasEvent) MessageMenuAction.reply,
        if (canReplyInThread && isSent) MessageMenuAction.replyInThread,
        if (message.canEdit && hasEvent) MessageMenuAction.edit,
        if (hasCopyableText) MessageMenuAction.copy,
        if (!message.isSticker) ...imageActions,
        if (message.canForward) MessageMenuAction.forward,
        if (message.isSticker) MessageMenuAction.addToMyStickers,
        if (message.content is AudioContent && canTranscribe)
          MessageMenuAction.transcribeAudio,
        if (MessageSelectionController.isSelectable(message))
          MessageMenuAction.select,
        if (message.canDelete && hasEvent) MessageMenuAction.delete,
      ],
      more: [
        if (canReplyPrivately && isSent && !message.isMe && !message.isSystem)
          MessageMenuAction.replyPrivately,
        if (message.isSticker) ...imageActions,
        if (hasSavableImage && !message.isSticker)
          MessageMenuAction.addToMyStickers,
        if (hasCopyableText) MessageMenuAction.selectText,
        if (isSent) MessageMenuAction.copyLink,
        if (message.hasEditHistory) MessageMenuAction.viewEditHistory,
        if (message.canPin && hasEvent)
          message.isPinned ? MessageMenuAction.unpin : MessageMenuAction.pin,
        if (!message.isMe && !message.isSystem && hasEvent)
          MessageMenuAction.report,
        if (canViewSource && isSent) MessageMenuAction.viewSource,
      ],
    );
  }
}

/// What the user picked in a message's context menu.
sealed class MessageMenuChoice {
  const MessageMenuChoice();
}

/// An emoji, or the URL of a custom one with its [shortcode], to react with.
final class MessageMenuReaction extends MessageMenuChoice {
  final String key;
  final String? shortcode;

  const MessageMenuReaction(this.key, {this.shortcode});

  @override
  bool operator ==(Object other) =>
      other is MessageMenuReaction &&
      other.key == key &&
      other.shortcode == shortcode;

  @override
  int get hashCode => Object.hash(key, shortcode);

  @override
  String toString() => 'MessageMenuReaction($key, shortcode: $shortcode)';
}

/// Opens the full emoji picker to react with.
final class MessageMenuMoreReactions extends MessageMenuChoice {
  const MessageMenuMoreReactions();
}

final class MessageMenuActionChoice extends MessageMenuChoice {
  final MessageMenuAction action;

  const MessageMenuActionChoice(this.action);
}
