// How the call log reads on the calls page: calls in a row that only repeat
// each other stand as one row with their count, under the day they started.
import 'package:meteor/models/call_log.dart';
import 'package:meteor/models/chat_call.dart';

/// Calls in a row of the same room, way and outcome on one day, the newest
/// first, shown as one row.
class CallLogGroup {
  final List<CallLogEntry> entries;

  const CallLogGroup(this.entries);

  CallLogEntry get newest => entries.first;

  int get count => entries.length;
}

/// The calls of one day, the newest first.
class CallLogDay {
  /// Local midnight of the day.
  final DateTime day;
  final List<CallLogGroup> groups;

  const CallLogDay(this.day, this.groups);
}

DateTime _localDay(DateTime time) {
  final local = time.toLocal();
  return DateTime(local.year, local.month, local.day);
}

bool _repeats(CallLogEntry earlier, CallLogEntry later) {
  final a = earlier.call;
  final b = later.call;
  return earlier.roomId == later.roomId &&
      a.outcome == b.outcome &&
      a.isOutgoing == b.isOutgoing &&
      a.isVideo == b.isVideo;
}

/// Splits [entries], the newest first, into days and the days into rows.
/// A call that is still open stands alone, as it may yet change; only the
/// newest call of a room can be.
List<CallLogDay> groupCallLog(List<CallLogEntry> entries) {
  final days = <CallLogDay>[];
  for (final entry in entries) {
    final day = _localDay(entry.call.startedAt);
    if (days.isEmpty || days.last.day != day) {
      days.add(CallLogDay(day, []));
    }
    final groups = days.last.groups;
    final last = groups.isEmpty ? null : groups.last;
    if (last != null &&
        !last.newest.call.isOpen &&
        _repeats(entry, last.entries.last)) {
      last.entries.add(entry);
    } else {
      groups.add(CallLogGroup([entry]));
    }
  }
  return days;
}
