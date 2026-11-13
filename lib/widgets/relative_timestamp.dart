/// Compact timestamps relative to today, as the room list shows them.
library;

import 'dart:async';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';

/// [timestamp] in the form of [formatRelativeTimestamp].
///
/// Rebuilds when the calendar day changes so a label left on screen across
/// midnight does not keep showing a bare clock time for yesterday's message.
class RelativeTimestamp extends StatelessWidget {
  final DateTime timestamp;
  final TextStyle? style;

  final TextOverflow? overflow;

  const RelativeTimestamp({
    super.key,
    required this.timestamp,
    this.style,
    this.overflow,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<DateTime>(
      valueListenable: CurrentDay.instance,
      builder: (context, today, _) => Text(
        formatRelativeTimestamp(timestamp, today, context.l10n),
        maxLines: 1,
        overflow: overflow,
        style: style,
      ),
    );
  }
}

/// Notifies listeners with the current calendar date whenever the day rolls
/// over, so date-relative labels stay accurate without per-label timers. The
/// timer only runs while someone listens.
class CurrentDay extends ValueNotifier<DateTime> {
  static final instance = CurrentDay._();

  Timer? _timer;

  CurrentDay._() : super(_startOfDay(DateTime.now()));

  @override
  void addListener(VoidCallback listener) {
    final wasIdle = !hasListeners;
    // Registered before the date is refreshed, since the first listener read
    // the value it holds before subscribing and must hear about a new day.
    super.addListener(listener);
    if (wasIdle) {
      value = _startOfDay(DateTime.now());
      _scheduleNextRollover();
    }
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _scheduleNextRollover() {
    final now = DateTime.now();
    final nextMidnight = _startOfDay(now).add(const Duration(days: 1));
    _timer?.cancel();
    _timer = Timer(
      nextMidnight.difference(now) + const Duration(seconds: 1),
      () {
        value = _startOfDay(DateTime.now());
        _scheduleNextRollover();
      },
    );
  }

  static DateTime _startOfDay(DateTime time) =>
      DateTime(time.year, time.month, time.day);
}

/// Formats [timestamp] relative to [today] (a date at local midnight): clock
/// time for today, "Yesterday", the weekday within the past week, `M/d`
/// within the current year, and a full date beyond that.
String formatRelativeTimestamp(
  DateTime timestamp,
  DateTime today,
  AppLocalizations l10n,
) {
  final local = timestamp.toLocal();
  final day = DateTime(local.year, local.month, local.day);
  final daysAgo = today.difference(day).inDays;
  final locale = l10n.localeName;

  if (daysAgo <= 0) return DateFormat.Hm(locale).format(local);
  if (daysAgo == 1) return l10n.yesterday;
  if (daysAgo < 7) return DateFormat.E(locale).format(local);
  if (local.year == today.year) return DateFormat.Md(locale).format(local);
  return DateFormat.yMd(locale).format(local);
}
