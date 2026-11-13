import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/call_log.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/pages/calls/call_log_groups.dart';

CallLogEntry _entry(
  String id, {
  String room = '!a:localhost',
  DateTime? at,
  ChatCallOutcome outcome = ChatCallOutcome.missed,
  bool outgoing = false,
  bool video = false,
  bool open = false,
}) => CallLogEntry(
  roomId: room,
  eventId: id,
  call: ChatCall(
    intent: video ? CallIntent.video : CallIntent.audio,
    outcome: outcome,
    isOutgoing: outgoing,
    isOpen: open,
    startedAt: at ?? DateTime(2026, 11, 13, 12),
  ),
);

List<List<List<String>>> _shape(List<CallLogEntry> entries) => [
  for (final day in groupCallLog(entries))
    [
      for (final group in day.groups)
        [for (final entry in group.entries) entry.eventId],
    ],
];

void main() {
  test('calls in a row that repeat each other make one row', () {
    expect(
      _shape([
        _entry(r'$3', at: DateTime(2026, 11, 13, 15)),
        _entry(r'$2', at: DateTime(2026, 11, 13, 14)),
        _entry(r'$1', at: DateTime(2026, 11, 13, 9)),
      ]),
      [
        [
          [r'$3', r'$2', r'$1'],
        ],
      ],
    );
  });

  test('a call of another room, way, kind or outcome starts a new row', () {
    expect(
      _shape([
        _entry(r'$6'),
        _entry(r'$5', room: '!b:localhost'),
        _entry(r'$4'),
        _entry(r'$3', outcome: ChatCallOutcome.declined),
        _entry(r'$2', video: true, outcome: ChatCallOutcome.declined),
        _entry(r'$1', outgoing: true, outcome: ChatCallOutcome.declined),
      ]),
      [
        [
          [r'$6'],
          [r'$5'],
          [r'$4'],
          [r'$3'],
          [r'$2'],
          [r'$1'],
        ],
      ],
    );
  });

  test('each day has its own rows, the newest first', () {
    final days = groupCallLog([
      _entry(r'$2', at: DateTime(2026, 11, 13, 1)),
      _entry(r'$1', at: DateTime(2026, 11, 12, 23)),
    ]);

    expect(
      [for (final day in days) day.day],
      [DateTime(2026, 11, 13), DateTime(2026, 11, 12)],
    );
    expect([for (final day in days) day.groups.single.count], [1, 1]);
  });

  test('a call that may still go on stands alone', () {
    expect(
      _shape([
        _entry(r'$3', open: true, outcome: ChatCallOutcome.ended),
        _entry(r'$2', outcome: ChatCallOutcome.ended),
        _entry(r'$1', outcome: ChatCallOutcome.ended),
      ]),
      [
        [
          [r'$3'],
          [r'$2', r'$1'],
        ],
      ],
    );
  });
}
