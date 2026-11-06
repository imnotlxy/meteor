import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/json.dart';

/// One entry of a room's `m.room.pinned_events` list.
///
/// [message] is `null` while the event is still being fetched, or when it was
/// redacted or could not be fetched at all.
class PinnedMessage {
  final String eventId;
  final ChatMessage? message;
  final bool isRedacted;

  const PinnedMessage({
    required this.eventId,
    this.message,
    this.isRedacted = false,
  });

  factory PinnedMessage.fromJson(JsonMap json) {
    final message = json.mapOrNull('message');
    return PinnedMessage(
      eventId: json.string('eventId'),
      message: message == null ? null : ChatMessage.fromJson(message),
      isRedacted: json.boolean('isRedacted'),
    );
  }
}

/// The pinned messages of a room, decoded from `PinnedMessagesData` in
/// `native/meteor-dto/src/messages.rs`.
class PinnedMessages {
  final String roomId;
  final bool canPin;
  final bool isLoading;

  /// In `m.room.pinned_events` order, i.e. the oldest pin first.
  final List<PinnedMessage> messages;

  const PinnedMessages({
    required this.roomId,
    required this.canPin,
    this.isLoading = false,
    required this.messages,
  });

  /// Element and the pinned messages page list the most recent pin first.
  List<PinnedMessage> get newestFirst => messages.reversed.toList();

  factory PinnedMessages.fromJson(JsonMap json) {
    return PinnedMessages(
      roomId: json.string('roomId'),
      canPin: json.boolean('canPin'),
      isLoading: json.boolean('isLoading'),
      messages: json.list('messages', PinnedMessage.fromJson),
    );
  }

  /// Short text for a pin in the banner and the pinned messages page.
  String previewTextOf(PinnedMessage pinned, AppLocalizations l10n) {
    final message = pinned.message;
    if (message != null) {
      return message.previewText(l10n);
    }
    if (pinned.isRedacted) {
      return l10n.pinnedMessageDeleted;
    }
    return isLoading
        ? l10n.pinnedMessageLoading
        : l10n.pinnedMessageUnavailable;
  }
}
