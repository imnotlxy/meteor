import 'package:flutter/foundation.dart';
import 'package:meteor/models/room_member.dart';

/// What the list of an @mention above the composer offers: a member, or the
/// whole room.
@immutable
sealed class MentionSuggestion {
  const MentionSuggestion();
}

/// `@room`, which notifies everyone in the room.
final class RoomMentionSuggestion extends MentionSuggestion {
  const RoomMentionSuggestion();

  @override
  bool operator ==(Object other) => other is RoomMentionSuggestion;

  @override
  int get hashCode => (RoomMentionSuggestion).hashCode;
}

final class MemberMentionSuggestion extends MentionSuggestion {
  const MemberMentionSuggestion(this.member);

  final RoomMember member;

  @override
  bool operator ==(Object other) =>
      other is MemberMentionSuggestion && identical(other.member, member);

  @override
  int get hashCode => identityHashCode(member);
}
