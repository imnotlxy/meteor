/// How the chat room tells the time of messages.
library;

import 'package:intl/intl.dart' show DateFormat;
import 'package:meteor/l10n/l10n.dart';

/// Formats the calendar day of [timestamp] for a timeline day separator,
/// relative to [now].
String formatDaySeparatorLabel(
  DateTime timestamp,
  DateTime now,
  AppLocalizations l10n,
) {
  final local = timestamp.toLocal();
  final day = DateTime(local.year, local.month, local.day);
  final today = DateTime(now.year, now.month, now.day);
  final daysAgo = today.difference(day).inDays;
  final locale = l10n.localeName;

  if (daysAgo == 0) return l10n.messageListToday;
  if (daysAgo == 1) return l10n.yesterday;
  if (daysAgo > 1 && daysAgo < 7) return DateFormat.EEEE(locale).format(local);
  if (local.year == today.year) {
    return DateFormat.MMMMEEEEd(locale).format(local);
  }
  return DateFormat.yMMMMd(locale).format(local);
}

/// Formats the wall-clock time of [timestamp] for a message bubble footer.
String formatMessageTime(DateTime timestamp) {
  final local = timestamp.toLocal();
  return '${twoDigits(local.hour)}:${twoDigits(local.minute)}';
}

String twoDigits(int value) => value.toString().padLeft(2, '0');

/// Whether both moments fall on the same day of the user's calendar.
bool isSameLocalDay(DateTime a, DateTime b) {
  final localA = a.toLocal();
  final localB = b.toLocal();
  return localA.year == localB.year &&
      localA.month == localB.month &&
      localA.day == localB.day;
}
