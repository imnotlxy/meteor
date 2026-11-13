import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/json.dart';

/// One call of the call log, which holds the calls of all the account's
/// joined rooms. Mirrors `CallLogEntryData` in
/// `native/meteor-dto/src/calls.rs`.
class CallLogEntry {
  final String roomId;

  /// Where the room's timeline shows the call.
  final String eventId;
  final ChatCall call;

  const CallLogEntry({
    required this.roomId,
    required this.eventId,
    required this.call,
  });

  factory CallLogEntry.fromJson(JsonMap json) => CallLogEntry(
    roomId: json.string('roomId'),
    eventId: json.string('eventId'),
    call: ChatCall.fromJson(json['call'] as JsonMap),
  );

  /// Where the next page of the log goes on from, after this entry.
  JsonMap get position => {
    'roomId': roomId,
    'eventId': eventId,
    'startedAtMillis': call.startedAt.millisecondsSinceEpoch,
  };
}

/// A page of the call log, the newest call first. Mirrors
/// `CallLogPageData`.
class CallLogPage {
  final List<CallLogEntry> entries;

  /// Older calls follow the last entry.
  final bool hasMore;

  const CallLogPage({required this.entries, required this.hasMore});

  factory CallLogPage.fromJson(JsonMap json) => CallLogPage(
    entries: json.list('entries', CallLogEntry.fromJson),
    hasMore: json.boolean('hasMore'),
  );
}
