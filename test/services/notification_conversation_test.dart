import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/notification_conversation.dart';

NotificationLine _line(String text, int at, {String sender = '@a:localhost'}) =>
    NotificationLine(
      senderId: sender,
      senderName: 'A',
      text: text,
      body: text,
      timestamp: DateTime.fromMillisecondsSinceEpoch(at),
    );

List<String> _texts(List<NotificationLine> lines) =>
    lines.map((line) => line.text).toList();

void main() {
  test('adds new messages after the ones shown', () {
    expect(_texts(mergeConversation([_line('a', 1)], [_line('b', 2)])), [
      'a',
      'b',
    ]);
  });

  test('keeps the latest lines only', () {
    final lines = mergeConversation(
      [for (var i = 0; i < maxConversationLines; i++) _line('$i', i)],
      [_line('new', 100)],
    );

    expect(lines, hasLength(maxConversationLines));
    expect(lines.first.text, '1');
    expect(lines.last.text, 'new');
  });

  test('a message that arrives late goes where it belongs', () {
    expect(_texts(mergeConversation([_line('b', 2)], [_line('a', 1)])), [
      'a',
      'b',
    ]);
  });

  test('lines of the same moment by different senders both stay', () {
    final lines = mergeConversation(
      [_line('a', 1)],
      [_line('b', 1, sender: '@b:localhost')],
    );

    expect(_texts(lines), ['a', 'b']);
  });

  test('a message shown again replaces its line', () {
    final lines = mergeConversation(
      [_line('undecrypted', 1), _line('b', 2)],
      [_line('decrypted', 1)],
    );

    expect(_texts(lines), ['decrypted', 'b']);
  });

  test('the own line of a failed reply counts as a line', () {
    final own = NotificationLine.own(
      'not sent',
      timestamp: DateTime.fromMillisecondsSinceEpoch(5),
    );

    final lines = mergeConversation([_line('a', 1)], [own]);

    expect(_texts(lines), ['a', 'not sent']);
    expect(lines.last.isOwn, isTrue);
  });
}
