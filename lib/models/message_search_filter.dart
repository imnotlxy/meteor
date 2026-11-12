import 'package:meteor/models/json.dart';
import 'package:meteor/models/room_member_profile.dart';

/// What a message carries, as message search filters it. Mirrors
/// `MessageContentKind` in `native/meteor-dto/src/messages.rs`.
enum MessageContentKind {
  /// Text, notices and emotes.
  text,
  image,
  video,

  /// Files, and audio that is not a voice message.
  file,

  /// MSC3245 voice messages.
  voice,
}

/// Narrows a message search to some senders, days and kinds of
/// message. Unset parts match everything; with any part set, a search needs
/// no query.
class MessageSearchFilter {
  final List<RoomMemberProfile> senders;

  /// Local calendar days, both inclusive; only the date part is used.
  final DateTime? firstDay;
  final DateTime? lastDay;
  final Set<MessageContentKind> kinds;

  const MessageSearchFilter({
    this.senders = const [],
    this.firstDay,
    this.lastDay,
    this.kinds = const {},
  });

  static const MessageSearchFilter none = MessageSearchFilter();

  bool get isEmpty => senders.isEmpty && !hasDateRange && kinds.isEmpty;

  bool get hasDateRange => firstDay != null && lastDay != null;

  MessageSearchFilter copyWith({
    List<RoomMemberProfile>? senders,
    Set<MessageContentKind>? kinds,
  }) => MessageSearchFilter(
    senders: senders ?? this.senders,
    firstDay: firstDay,
    lastDay: lastDay,
    kinds: kinds ?? this.kinds,
  );

  MessageSearchFilter withDateRange(DateTime? firstDay, DateTime? lastDay) =>
      MessageSearchFilter(
        senders: senders,
        firstDay: firstDay,
        lastDay: lastDay,
        kinds: kinds,
      );

  /// Encodes `MessageSearchFilterData`. Days become local midnights, the end
  /// exclusive, so the range covers the last day whatever the time zone.
  JsonMap toJson() {
    final firstDay = this.firstDay;
    final lastDay = this.lastDay;
    return {
      'senderIds': [for (final sender in senders) sender.userId],
      if (firstDay != null && lastDay != null) ...{
        'fromMillis': DateTime(
          firstDay.year,
          firstDay.month,
          firstDay.day,
        ).millisecondsSinceEpoch,
        'untilMillis': DateTime(
          lastDay.year,
          lastDay.month,
          lastDay.day + 1,
        ).millisecondsSinceEpoch,
      },
      'kinds': [
        for (final kind in MessageContentKind.values)
          if (kinds.contains(kind)) kind.name,
      ],
    };
  }
}
