import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/deleted_runs.dart';

ChatMessage _text(int index, {DateTime? at}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@bob:localhost',
  senderName: 'Bob',
  body: 'message $index',
  timestamp: at ?? DateTime(2026, 11, 3, 12, index),
);

ChatMessage _deleted(
  int index, {
  String? by = '@carol:localhost',
  String? byName = 'Carol',
  bool byMe = false,
  DateTime? at,
}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@bob:localhost',
  senderName: 'Bob',
  body: '',
  content: RedactedContent(
    ChatRedaction(
      redactedById: by,
      redactedByName: byName,
      isRedactedByMe: byMe,
    ),
  ),
  timestamp: at ?? DateTime(2026, 11, 3, 12, index),
);

List<List<String>> _idsOf(List<DeletedRun> runs) => [
  for (final run in runs) [for (final member in run.members) member.id],
];

FoldedDeletedRuns _fold(
  List<ChatMessage> messages, {
  Set<String> expandedKeys = const {},
}) => foldDeletedRuns(
  messages,
  findDeletedRuns(messages),
  expandedKeys: expandedKeys,
);

/// Counts how often it is asked whether it holds something.
class _CountingSet extends SetBase<String> {
  final Set<String> _inner;
  int lookups = 0;

  _CountingSet(this._inner);

  @override
  bool contains(Object? element) {
    lookups++;
    return _inner.contains(element);
  }

  @override
  bool add(String value) => _inner.add(value);
  @override
  Iterator<String> get iterator => _inner.iterator;
  @override
  int get length => _inner.length;
  @override
  String? lookup(Object? element) => _inner.lookup(element);
  @override
  bool remove(Object? value) => _inner.remove(value);
  @override
  Set<String> toSet() => _inner.toSet();
}

void main() {
  group('findDeletedRuns', () {
    test('takes two or more deleted messages in a row as one run', () {
      final runs = findDeletedRuns([
        _text(0),
        _deleted(1),
        _deleted(2),
        _deleted(3),
        _text(4),
      ]);

      expect(_idsOf(runs), [
        ['id1', 'id2', 'id3'],
      ]);
    });

    test('leaves a deleted message on its own alone', () {
      expect(findDeletedRuns([_text(0), _deleted(1), _text(2)]), isEmpty);
      expect(findDeletedRuns([_deleted(0)]), isEmpty);
      expect(findDeletedRuns(const []), isEmpty);
    });

    test('splits at a message that is shown between them', () {
      final runs = findDeletedRuns([
        _deleted(0),
        _deleted(1),
        _text(2),
        _deleted(3),
        _deleted(4),
        _text(5),
        _deleted(6),
      ]);

      expect(_idsOf(runs), [
        ['id0', 'id1'],
        ['id3', 'id4'],
      ]);
    });

    test('splits at midnight, where the date line stands', () {
      final runs = findDeletedRuns([
        _deleted(0, at: DateTime(2026, 11, 3, 23, 58)),
        _deleted(1, at: DateTime(2026, 11, 3, 23, 59)),
        _deleted(2, at: DateTime(2026, 11, 4, 0, 1)),
        _deleted(3, at: DateTime(2026, 11, 4, 0, 2)),
        _deleted(4, at: DateTime(2026, 11, 5, 0, 2)),
      ]);

      expect(_idsOf(runs), [
        ['id0', 'id1'],
        ['id2', 'id3'],
      ]);
    });

    test('splits at a message still leaving, until it has gone', () {
      final messages = [
        _deleted(0),
        _deleted(1),
        _deleted(2),
        _deleted(3),
        _deleted(4),
        _text(5),
      ];

      expect(
        _idsOf(findDeletedRuns(messages, isLeaving: (m) => m.id == 'id2')),
        [
          ['id0', 'id1'],
          ['id3', 'id4'],
        ],
      );
      expect(
        _idsOf(findDeletedRuns(messages, isLeaving: (m) => m.id == 'id3')),
        [
          ['id0', 'id1', 'id2'],
        ],
      );
      expect(_idsOf(findDeletedRuns(messages)), [
        ['id0', 'id1', 'id2', 'id3', 'id4'],
      ]);
    });

    test('reaches both ends of the timeline', () {
      final runs = findDeletedRuns([
        _deleted(0),
        _deleted(1),
        _text(2),
        _deleted(3),
        _deleted(4),
      ]);

      expect(_idsOf(runs), [
        ['id0', 'id1'],
        ['id3', 'id4'],
      ]);
    });
  });

  group('foldedRunsByMemberId', () {
    test('maps the members of folded runs only', () {
      final runs = findDeletedRuns([
        _deleted(0),
        _deleted(1),
        _text(2),
        _deleted(3),
        _deleted(4),
      ]);

      final byMember = foldedRunsByMemberId(runs, {r'$event4'});

      expect(byMember.keys, ['id0', 'id1']);
      expect(identical(byMember['id1'], runs.first), isTrue);
    });

    test('looks at each member once, however long the run', () {
      const count = 5000;
      final runs = findDeletedRuns([
        for (var index = 0; index < count; index++)
          _deleted(index, at: DateTime(2026, 11, 3, 12)),
      ]);
      final expandedKeys = _CountingSet({'elsewhere'});

      final byMember = foldedRunsByMemberId(runs, expandedKeys);

      expect(byMember, hasLength(count));
      expect(expandedKeys.lookups, lessThanOrEqualTo(count));
    });
  });

  group('foldDeletedRuns', () {
    final messages = [
      _text(0),
      _deleted(1),
      _deleted(2),
      _deleted(3),
      _text(4),
      _deleted(5),
    ];

    test('shows the oldest member of a folded run for all of it', () {
      final folded = _fold(messages);

      expect(
        [for (final m in folded.shown) m.id],
        ['id0', 'id1', 'id4', 'id5'],
      );
      expect(folded.headers, {
        'id1': const DeletedRunHeader(
          count: 3,
          isExpanded: false,
          deletedByName: 'Carol',
        ),
      });
      expect(folded.isHidden(messages[2]), isTrue);
      expect(folded.isHidden(messages[1]), isFalse);
      expect(folded.isHidden(messages[5]), isFalse);
      expect(folded.foldedRunOf('id1')!.members.last.id, 'id3');
    });

    test('shows every member of a run with an unfolded member', () {
      final folded = _fold(messages, expandedKeys: {r'$event2'});

      expect(folded.shown, messages);
      expect(folded.headers['id1']!.isExpanded, isTrue);
      expect(folded.headers['id1']!.count, 3);
      expect(folded.foldedRunOf('id1'), isNull);
    });

    test('returns the same list when there is nothing to fold', () {
      final plain = [_text(0), _deleted(1), _text(2)];

      expect(identical(_fold(plain).shown, plain), isTrue);
      expect(_fold(plain).headers, isEmpty);
    });

    test('names who deleted them only when it was one person', () {
      DeletedRunHeader headerOf(List<ChatMessage> run) =>
          _fold(run).headers.values.single;

      expect(
        headerOf([_deleted(0), _deleted(1)]),
        const DeletedRunHeader(
          count: 2,
          isExpanded: false,
          deletedByName: 'Carol',
        ),
      );
      expect(
        headerOf([
          _deleted(0),
          _deleted(1, by: '@dave:localhost', byName: 'Dave'),
        ]),
        const DeletedRunHeader(count: 2, isExpanded: false),
      );
      expect(
        headerOf([
          _deleted(0, by: '@me:localhost', byName: 'Me', byMe: true),
          _deleted(1, by: '@me:localhost', byName: 'Me', byMe: true),
        ]),
        const DeletedRunHeader(
          count: 2,
          isExpanded: false,
          isDeletedByMe: true,
        ),
      );
      expect(
        headerOf([
          _deleted(0, by: null, byName: null),
          _deleted(1, by: null, byName: null),
        ]),
        const DeletedRunHeader(count: 2, isExpanded: false),
      );
      expect(
        headerOf([_deleted(0, byName: null), _deleted(1, byName: null)])
            .deletedByName,
        '@carol:localhost',
      );
    });
  });
}
