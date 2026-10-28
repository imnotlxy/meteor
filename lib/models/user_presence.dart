import 'package:meteor/models/json.dart';

/// A user's Matrix presence. [unknown] means the server does not share
/// presence (or has not told us yet), so the UI shows nothing at all.
enum PresenceState { online, unavailable, offline, unknown }

/// Presence of one Matrix user, decoded from `UserPresenceData` in
/// `native/hub/src/dto/presence.rs`.
class UserPresence {
  final String userId;
  final PresenceState state;

  /// When the user was last active, if the server told us recently enough
  /// for the time to be accurate.
  final DateTime? lastActive;
  final bool currentlyActive;
  final String? statusMessage;

  const UserPresence({
    required this.userId,
    required this.state,
    this.lastActive,
    this.currentlyActive = false,
    this.statusMessage,
  });

  const UserPresence.unknown(this.userId)
    : state = PresenceState.unknown,
      lastActive = null,
      currentlyActive = false,
      statusMessage = null;

  factory UserPresence.fromJson(JsonMap json) {
    final lastActiveMillis = json.integerOrNull('lastActiveMillis');
    return UserPresence(
      userId: json.string('userId'),
      state: enumFromJson(PresenceState.values, json.string('presence')),
      lastActive: lastActiveMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastActiveMillis),
      currentlyActive: json.boolean('currentlyActive'),
      statusMessage: json.stringOrNull('statusMsg'),
    );
  }

  bool get isKnown => state != PresenceState.unknown;

  /// "Online", "Idle", "Last seen 5 min ago" or "Offline"; `null` when
  /// presence is unknown.
  String? stateLabel(DateTime now) {
    return switch (state) {
      PresenceState.online => 'Online',
      PresenceState.unavailable => 'Idle',
      PresenceState.offline => switch (lastActive) {
        final lastActive? => lastSeenLabel(lastActive, now),
        null => 'Offline',
      },
      PresenceState.unknown => null,
    };
  }

  /// [stateLabel] followed by the status message, for one-line subtitles.
  String? summary(DateTime now) {
    final label = stateLabel(now);
    final statusMessage = this.statusMessage;
    if (label == null || statusMessage == null) {
      return label;
    }
    return '$label · $statusMessage';
  }

  @override
  bool operator ==(Object other) {
    return other is UserPresence &&
        other.userId == userId &&
        other.state == state &&
        other.lastActive == lastActive &&
        other.currentlyActive == currentlyActive &&
        other.statusMessage == statusMessage;
  }

  @override
  int get hashCode =>
      Object.hash(userId, state, lastActive, currentlyActive, statusMessage);
}

/// Coarse relative time, so a label only changes every minute at most.
String lastSeenLabel(DateTime lastActive, DateTime now) {
  final elapsed = now.difference(lastActive);
  if (elapsed.inMinutes < 1) {
    return 'Last seen just now';
  }
  if (elapsed.inHours < 1) {
    return 'Last seen ${elapsed.inMinutes} min ago';
  }
  if (elapsed.inDays < 1) {
    return 'Last seen ${elapsed.inHours} h ago';
  }
  if (elapsed.inDays == 1) {
    return 'Last seen yesterday';
  }
  if (elapsed.inDays < 30) {
    return 'Last seen ${elapsed.inDays} days ago';
  }
  return 'Last seen over a month ago';
}
