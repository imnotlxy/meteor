import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/generated/presence.g.dart';

export 'package:meteor/models/generated/presence.g.dart' show UserPresence;

export 'package:meteor/models/generated/presence.g.dart' show PresenceState;

/// What the user interface asks of a [UserPresence].
extension UserPresenceReading on UserPresence {
  bool get isKnown => state != PresenceState.unknown;

  /// "Online", "Idle", "Last seen 5 min ago" or "Offline"; `null` when
  /// presence is unknown.
  String? stateLabel(AppLocalizations l10n, DateTime now) {
    return switch (state) {
      PresenceState.online => l10n.presenceOnline,
      PresenceState.unavailable => l10n.presenceIdle,
      PresenceState.offline => switch (lastActive) {
        final lastActive? => lastSeenLabel(l10n, lastActive, now),
        null => l10n.presenceOffline,
      },
      PresenceState.unknown => null,
    };
  }

  /// [stateLabel] followed by the status message, for one-line subtitles.
  String? summary(AppLocalizations l10n, DateTime now) {
    final label = stateLabel(l10n, now);
    final statusMessage = this.statusMessage;
    if (label == null || statusMessage == null) {
      return label;
    }
    return l10n.presenceWithStatusMessage(label, statusMessage);
  }
}

/// Coarse relative time, so a label only changes every minute at most.
String lastSeenLabel(AppLocalizations l10n, DateTime lastActive, DateTime now) {
  final elapsed = now.difference(lastActive);
  if (elapsed.inMinutes < 1) {
    return l10n.presenceLastSeenJustNow;
  }
  if (elapsed.inHours < 1) {
    return l10n.presenceLastSeenMinutesAgo(elapsed.inMinutes);
  }
  if (elapsed.inDays < 1) {
    return l10n.presenceLastSeenHoursAgo(elapsed.inHours);
  }
  if (elapsed.inDays == 1) {
    return l10n.presenceLastSeenYesterday;
  }
  if (elapsed.inDays < 30) {
    return l10n.presenceLastSeenDaysAgo(elapsed.inDays);
  }
  return l10n.presenceLastSeenOverAMonthAgo;
}
