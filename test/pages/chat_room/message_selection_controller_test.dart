import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';

const _joined = RoomEventContent(
  RoomEvent(kind: RoomEventKind.memberJoined, senderName: 'Alice'),
);

ChatMessage _message(
  String id, {
  String body = 'hello',
  String senderName = 'Alice',
  bool isSystem = false,
  bool hasEventId = true,
  bool canDelete = true,
  bool canForward = true,
}) => ChatMessage(
  id: id,
  eventId: hasEventId ? '\$$id' : null,
  content: isSystem ? _joined : TextContent.text,
  senderId: '@alice:localhost',
  senderName: senderName,
  body: body,
  timestamp: DateTime(2026),
  canDelete: canDelete,
  canForward: canForward,
);

void main() {
  group('Ranges of a MessageSelectionController', () {
    late MessageSelectionController selection;
    final timeline = [for (final id in 'abcdef'.split('')) _message(id)];

    setUp(() => selection = MessageSelectionController());
    tearDown(() => selection.dispose());

    List<String> selectedIds() => [
      for (final message in selection.selectedIn(timeline)) message.id,
    ];

    test('a range notifies only when it changes what is selected', () {
      selection.start(timeline[1]);
      var notifications = 0;
      selection.addListener(() => notifications++);

      expect(selection.extendRangeTo(timeline[3], timeline), isTrue);
      expect(selection.extendRangeTo(timeline[3], timeline), isFalse);

      expect(selectedIds(), ['b', 'c', 'd']);
      expect(notifications, 1);
    });

    test('a range begins anew at its target once its anchor is gone', () {
      selection
        ..start(timeline[1])
        ..toggle(timeline[4]);
      final withoutAnchor = [...timeline]..removeAt(4);
      selection.syncWith(withoutAnchor);

      expect(selection.extendRangeTo(timeline[2], withoutAnchor), isTrue);
      expect(selectedIds(), ['b', 'c']);

      selection.extendRangeTo(timeline[0], withoutAnchor);
      expect(selectedIds(), ['a', 'b', 'c']);
    });

    test('a range that shrinks does not bring back a message that left', () {
      selection
        ..start(timeline[0])
        ..toggle(timeline[2])
        ..startDrag(timeline[3])
        ..extendRangeTo(timeline[1], timeline);
      expect(selectedIds(), ['a', 'b', 'c', 'd']);

      final withoutC = [...timeline]..removeAt(2);
      selection
        ..syncWith(withoutC)
        ..extendRangeTo(timeline[3], withoutC);

      expect(selection.selectedMessages.map((m) => m.id), ['a', 'd']);
    });

    test('the timeline changing during a drag that has deselected '
        'everything does not end the mode', () {
      selection
        ..start(timeline[0])
        ..startDrag(timeline[0])
        ..syncWith(timeline);
      expect(selection.isActive, isTrue);

      selection.extendRangeTo(timeline[1], timeline);
      selection.extendRangeTo(timeline[0], timeline);
      expect(selection.isActive, isTrue);

      selection.endDrag();
      expect(selection.isActive, isFalse);
    });

    test('after a drag that deselected, a range from where it ended '
        'selects', () {
      selection.start(timeline[0]);
      for (final message in timeline.skip(1)) {
        selection.toggle(message);
      }
      selection
        ..startDrag(timeline[2])
        ..extendRangeTo(timeline[4], timeline)
        ..endDrag();
      expect(selectedIds(), ['a', 'b', 'f']);

      selection.extendRangeTo(timeline[3], timeline);
      expect(selectedIds(), ['a', 'b', 'd', 'e', 'f']);
    });

    test('nothing is dragged outside the selection mode', () {
      selection.startDrag(timeline[0]);

      expect(selection.isDragging, isFalse);
      expect(selection.isActive, isFalse);
    });
  });

  group('MessageSelectionController', () {
    late MessageSelectionController selection;

    setUp(() => selection = MessageSelectionController());
    tearDown(() => selection.dispose());

    test('starts with the long-pressed message selected', () {
      selection.start(_message('a'));

      expect(selection.isActive, isTrue);
      expect(selection.count, 1);
      expect(selection.isSelected('a'), isTrue);
    });

    test('ignores system events and unsent local echoes', () {
      selection.start(_message('system', isSystem: true));
      expect(selection.isActive, isFalse);

      selection.start(_message('a'));
      selection.toggle(_message('local', hasEventId: false));
      expect(selection.count, 1);
    });

    test('leaves selection mode when the last message is deselected', () {
      final message = _message('a');
      selection
        ..start(message)
        ..toggle(_message('b'))
        ..toggle(message);
      expect(selection.isActive, isTrue);

      selection.toggle(_message('b'));
      expect(selection.isActive, isFalse);
      expect(selection.count, 0);
    });

    test('bulk actions require every selected message to allow them', () {
      selection
        ..start(_message('a'))
        ..toggle(_message('b', canDelete: false));

      expect(selection.canForwardAll, isTrue);
      expect(selection.canDeleteAll, isFalse);

      selection.toggle(_message('c', canForward: false));
      expect(selection.canForwardAll, isFalse);
    });

    test('drops messages that were redacted or left the timeline', () {
      selection
        ..start(_message('a'))
        ..toggle(_message('b'))
        ..toggle(_message('c'));

      selection.syncWith([
        _message('a', canDelete: false),
        _message('b', isSystem: true),
      ]);

      expect(selection.count, 1);
      expect(selection.canDeleteAll, isFalse);

      selection.syncWith(const []);
      expect(selection.isActive, isFalse);
    });

    test('returns selected messages in timeline order', () {
      final timeline = [_message('1'), _message('2'), _message('3')];
      selection
        ..start(timeline[2])
        ..toggle(timeline[0]);

      expect(selection.selectedIn(timeline).map((m) => m.id), ['1', '3']);
    });
  });

  group('selectionClipboardText', () {
    test('copies a single message verbatim', () {
      expect(selectionClipboardText([_message('a', body: 'hi')]), 'hi');
    });

    test('prefixes senders and skips messages without text', () {
      final text = selectionClipboardText([
        _message('a', body: 'Saturday?'),
        _message('b', body: ''),
        _message('c', body: 'Sure', senderName: 'Bob'),
      ]);

      expect(text, 'Alice: Saturday?\nBob: Sure');
    });
  });

  group('countFailures', () {
    test('runs every item with bounded concurrency', () async {
      var inFlight = 0;
      var peak = 0;
      final failures = await countFailures(List.generate(10, (i) => i), (
        item,
      ) async {
        inFlight++;
        peak = inFlight > peak ? inFlight : peak;
        await Future<void>.delayed(Duration.zero);
        inFlight--;
        if (item.isOdd) throw StateError('failed $item');
      }, concurrency: 3);

      expect(failures, 5);
      expect(peak, 3);
    });

    test('handles an empty batch', () async {
      expect(await countFailures(const <int>[], (_) async {}), 0);
    });
  });
}
