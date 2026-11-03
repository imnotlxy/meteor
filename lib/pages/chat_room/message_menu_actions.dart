import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';

/// Actions offered by a message's context menu.
enum MessageMenuAction {
  reply,
  replyInThread,
  edit,
  copy,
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
}

/// The actions a message's context menu shows directly, and the less frequent
/// ones that go behind "more".
class MessageMenuActions {
  final List<MessageMenuAction> primary;
  final List<MessageMenuAction> more;

  const MessageMenuActions({required this.primary, required this.more});

  /// Sticker and audio actions stay at the top level because they are the
  /// main thing to do with those messages, which have nothing to copy.
  factory MessageMenuActions.forMessage(
    ChatMessage message, {
    required bool canReplyInThread,
    required bool canTranscribe,
  }) {
    final hasEvent = message.eventId != null;
    final hasCopyableText = message.body.isNotEmpty && !message.isSticker;
    return MessageMenuActions(
      primary: [
        if (hasEvent) MessageMenuAction.reply,
        if (canReplyInThread && hasEvent && message.sendState == null)
          MessageMenuAction.replyInThread,
        if (message.canEdit && hasEvent) MessageMenuAction.edit,
        if (hasCopyableText) MessageMenuAction.copy,
        if (message.canForward) MessageMenuAction.forward,
        if (message.isSticker && message.plainImageUrl != null)
          MessageMenuAction.addToMyStickers,
        if (message.hasAudio && canTranscribe)
          MessageMenuAction.transcribeAudio,
        if (message.canDelete && hasEvent) MessageMenuAction.delete,
      ],
      more: [
        if (hasCopyableText) MessageMenuAction.selectText,
        if (hasEvent && message.sendState == null) MessageMenuAction.copyLink,
        if (message.hasEditHistory) MessageMenuAction.viewEditHistory,
        if (MessageSelectionController.isSelectable(message))
          MessageMenuAction.select,
        if (message.canPin && hasEvent)
          message.isPinned ? MessageMenuAction.unpin : MessageMenuAction.pin,
        if (!message.isMe && !message.isSystem && hasEvent)
          MessageMenuAction.report,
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
