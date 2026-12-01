import 'package:meteor/services/push/push_notification_content.dart';

/// How many of a room's latest messages its notification keeps.
const maxConversationLines = 6;

/// One message of a room's notification.
class NotificationLine {
  const NotificationLine({
    required this.senderId,
    required this.senderName,
    required this.text,
    required this.body,
    required this.timestamp,
    this.eventId,
  });

  /// What the user tried to send themselves, in the words of [text].
  NotificationLine.own(this.text, {required this.timestamp})
    : senderId = null,
      senderName = null,
      body = text,
      eventId = null;

  /// `null` for the user's own line.
  final String? senderId;
  final String? senderName;

  /// The message by itself, for a platform that shows the sender separately.
  final String text;

  /// The message for a plain text notification, naming its sender if needed.
  final String body;
  final DateTime timestamp;

  /// The event of the message, which a line read back from what the system
  /// shows lacks.
  final String? eventId;

  bool get isOwn => senderId == null;

  /// By the event where both lines know it. The system only keeps the sender
  /// and the moment, which is the moment the event was sent for every way
  /// that tells of messages, so that those still match. Two messages a bridge
  /// or bot sends in the same millisecond are then one line once read back,
  /// which an event id the system would keep could only tell apart.
  bool isSameMessageAs(NotificationLine other) {
    final (mine, theirs) = (eventId, other.eventId);
    if (mine != null && theirs != null) {
      return mine == theirs;
    }
    return senderId == other.senderId && timestamp == other.timestamp;
  }
}

/// What a room's notification shows once [incoming] arrived after [shown]:
/// the latest lines, oldest first. A line for a message already shown takes
/// its place, as when a message that could not be read gets decrypted.
List<NotificationLine> mergeConversation(
  Iterable<NotificationLine> shown,
  Iterable<NotificationLine> incoming,
) {
  final lines = shown.toList();
  for (final line in incoming) {
    final index = lines.indexWhere(line.isSameMessageAs);
    if (index >= 0) {
      lines[index] = line;
    } else {
      lines.add(line);
    }
  }
  // Stable, so lines of the same moment stay in the order they came in.
  final ordered = _sortedByTime(lines);
  return ordered.length <= maxConversationLines
      ? ordered
      : ordered.sublist(ordered.length - maxConversationLines);
}

List<NotificationLine> _sortedByTime(List<NotificationLine> lines) {
  final indexed = lines.indexed.toList()
    ..sort((a, b) {
      final byTime = a.$2.timestamp.compareTo(b.$2.timestamp);
      return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
    });
  return [for (final (_, line) in indexed) line];
}

/// A new message for a room's notification.
class RoomNotification {
  const RoomNotification({
    required this.roomId,
    required this.roomName,
    required this.isDirect,
    required this.isMention,
    required this.line,
    this.accountId,
    this.eventId,
    this.avatarUrl,
    this.avatarPath,
    this.senderAvatarUrl,
    this.senderAvatarPath,
    this.isUnreadable = false,
  });

  /// What Rust said to show of an event, as it is: the words are Rust's.
  /// [moment] stands in for an event that has none of its own, like an
  /// invite. Only for [content] that [PushNotificationContent.shows].
  factory RoomNotification.of(
    PushNotificationContent content, {
    required String? accountId,
    DateTime? moment,
  }) {
    final title = content.title ?? '';
    return RoomNotification(
      accountId: accountId,
      roomId: content.roomId,
      roomName: title,
      isDirect: content.isDirect,
      isMention: content.isMention,
      eventId: content.eventId,
      avatarUrl: content.roomAvatarUrl,
      avatarPath: content.roomAvatarPath,
      senderAvatarUrl: content.senderAvatarUrl,
      senderAvatarPath: content.senderAvatarPath,
      isUnreadable: content.isUnreadable,
      line: NotificationLine(
        senderId: content.senderId ?? content.roomId,
        senderName: content.senderName ?? content.senderId ?? title,
        text: content.text ?? '',
        body: content.body ?? '',
        timestamp: moment ?? content.timestamp ?? DateTime.now(),
        eventId: content.eventId,
      ),
    );
  }

  /// `null` for the account that is running.
  final String? accountId;
  final String roomId;
  final String roomName;
  final bool isDirect;
  final bool isMention;
  final NotificationLine line;
  final String? eventId;
  final String? avatarUrl;

  /// The file Rust keeps a small picture of [avatarUrl] in, if it has one.
  final String? avatarPath;
  final String? senderAvatarUrl;

  /// Like [avatarPath], of [senderAvatarUrl].
  final String? senderAvatarPath;

  /// Says only that the message is encrypted, which nothing that told of it
  /// already may be replaced with.
  final bool isUnreadable;
}
