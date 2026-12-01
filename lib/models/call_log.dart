import 'package:meteor/models/generated/calls.g.dart';

export 'package:meteor/models/generated/calls.g.dart'
    show CallLogEntry, CallLogPage;

/// What the user interface asks of a [CallLogEntry].
extension CallLogEntryReading on CallLogEntry {
  /// Where the next page of the log goes on from, after this entry.
  CallLogPosition get position => CallLogPosition(
    roomId: roomId,
    eventId: eventId,
    startedAtMillis: call.startedAt.millisecondsSinceEpoch,
  );
}
