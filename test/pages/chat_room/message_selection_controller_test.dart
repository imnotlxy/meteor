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
