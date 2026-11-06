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
  });

  /// What the user tried to send themselves, in the words of [text].
  NotificationLine.own(this.text, {required this.timestamp})
    : senderId = null,
      senderName = null,
      body = text;

  /// `null` for the user's own line.
  final String? senderId;
  final String? senderName;

  /// The message by itself, for a platform that shows the sender separately.
  final String text;

  /// The message for a plain text notification, naming its sender if needed.
  final String body;
  final DateTime timestamp;

  bool get isOwn => senderId == null;

  bool isSameMessageAs(NotificationLine other) =>
      senderId == other.senderId && timestamp == other.timestamp;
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
    this.senderAvatarUrl,
  });

  /// `null` for the account that is running.
  final String? accountId;
  final String roomId;
  final String roomName;
  final bool isDirect;
  final bool isMention;
  final NotificationLine line;
  final String? eventId;
  final String? avatarUrl;
  final String? senderAvatarUrl;
}
