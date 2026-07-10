import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

void main() {
  group('Matrix HTML lists', () {
    test('renders unordered list items with bullets and compact spacing', () {
      final text = parseMessageHtmlForTesting(
        '<p>Before</p>'
        '<ul><li>Apple</li><li><strong>Banana</strong></li></ul>'
        '<p>After</p>',
      );

      expect(text, 'Before\n\n• Apple\n• Banana\n\nAfter');
    });

    test('indents nested unordered lists and varies their marker', () {
      final text = parseMessageHtmlForTesting(
        '<ul>'
        '<li>Parent<ul><li>Child</li></ul></li>'
        '<li>Next</li>'
        '</ul>',
      );

      expect(text, '• Parent\n  ◦ Child\n• Next');
    });

    test('numbers ordered lists from the configured start', () {
      final text = parseMessageHtmlForTesting(
        '<ol start="3"><li>Third</li><li>Fourth</li></ol>',
      );

      expect(text, '3. Third\n4. Fourth');
    });

    test('renders mixed nested list types', () {
      final text = parseMessageHtmlForTesting(
        '<ol><li>First<ul><li>Detail</li></ul></li><li>Second</li></ol>',
      );

      expect(text, '1. First\n  ◦ Detail\n2. Second');
    });
  });
}
