import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/generated/rooms.g.dart';

export 'package:meteor/models/generated/rooms.g.dart' show DirectPartner;

export 'package:meteor/models/generated/rooms.g.dart'
    show
        Inviter,
        RoomMessageBrief,
        RoomNotificationMode,
        RoomPredecessor,
        RoomPriority,
        RoomSuccessor,
        RoomSummary;

/// What the user interface asks of a [DirectPartner].
extension DirectPartnerReading on DirectPartner {
  /// Whether the chat is where [otherUserId] gets messages, which leaves
  /// nothing to offer for messaging them from it.
  bool reaches(String otherUserId) => isPresent && userId == otherUserId;
}

/// What the user interface asks of a [RoomSummary].
extension RoomSummaryReading on RoomSummary {
  /// Whether the `m.direct` flag can be toggled for this room.
  bool get canToggleDirect =>
      !isInvited && (isDirect || activeMembersCount == 2);

  /// A room carrying both tags, from another client or a change that
  /// stopped half way, stays a favourite until either is chosen again.
  RoomPriority get priority => isPinned
      ? RoomPriority.favourite
      : isLowPriority
      ? RoomPriority.lowPriority
      : RoomPriority.normal;

  /// Whether the room waits for the user, through unread messages or their
  /// own mark.
  bool get isUnread =>
      unreadCount > 0 || unreadMentionsCount > 0 || isMarkedUnread;

  /// The latest message of the room, which a reaction shown as [lastMessage]
  /// is not: the room keeps its place in lists and notifies by this one.
  RoomMessageBrief? get latestMessage =>
      lastMessage?.preview.type == MessagePreviewType.reaction
      ? lastMessage?.covered
      : lastMessage;

  /// The name before the room list preview of [lastMessage]. A one-to-one
  /// direct chat is already named after its partner, so their messages go
  /// unprefixed; a direct chat someone else joined, or one only marked as
  /// direct, keeps naming senders.
  String? lastMessageSenderLabel(AppLocalizations l10n) {
    final message = lastMessage;
    if (message == null) return null;
    final isFromPartner =
        !message.isOwnMessage &&
        isDirect &&
        activeMembersCount <= 2 &&
        message.senderId == directUserId;
    if (isFromPartner) return null;
    return message.senderLabel(l10n);
  }
}

/// What the user interface asks of a [RoomMessageBrief].
extension RoomMessageBriefReading on RoomMessageBrief {
  /// What a list shows of this message.
  MessagePreview? get shownPreview => awaitsKey ? null : preview;

  /// Short label of who sent this message, or null for system events whose
  /// content already names the actor (e.g. "Alice joined the room").
  String? senderLabel(AppLocalizations l10n) {
    if (isSystem) return null;
    return isOwnMessage ? l10n.roomTileSenderYou : senderName;
  }
}
