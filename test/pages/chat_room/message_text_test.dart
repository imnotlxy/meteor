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

  group('Matrix HTML inline images', () {
    test('records emoticons without disturbing surrounding styles', () {
      const html =
          '<b>Hi <img data-mx-emoticon src="mxc://localhost/cat" '
          'alt=":cat:" title=":cat:" height="32" /> there</b> after';

      expect(parseMessageHtmlForTesting(html), 'Hi \uFFFC there after');
      expect(parseMessageHtmlImagesForTesting(html), [
        (3, 'mxc://localhost/cat', ':cat:', true),
      ]);
    });

    test('keeps unclosed and plain images out of the style stack', () {
      const html =
          '<em>a<img src="mxc://localhost/photo" alt="photo"></em>'
          '<a href="https://example.org">link</a>';

      expect(parseMessageHtmlForTesting(html), 'a\uFFFClink');
      expect(parseMessageHtmlImagesForTesting(html), [
        (1, 'mxc://localhost/photo', 'photo', false),
      ]);
    });

    test('recognizes sanitized emoticons by their shortcode alt text', () {
      const html = '<img src="mxc://localhost/cat" alt=":cat:" height="32">';

      expect(parseMessageHtmlImagesForTesting(html).single.$4, isTrue);
    });

    test('falls back to alt text for non-mxc images', () {
      const html = 'see <img src="https://example.org/x.png" alt="[x]" />';

      expect(parseMessageHtmlForTesting(html), 'see [x]');
      expect(parseMessageHtmlImagesForTesting(html), isEmpty);
    });

    test('ignores attributes that merely end with the wanted name', () {
      const html =
          '<img data-src="https://example.org/x.png" src="mxc://localhost/y" '
          'alt="y" />';

      expect(
        parseMessageHtmlImagesForTesting(html).single.$2,
        'mxc://localhost/y',
      );
    });

    test('treats up to three emoticons and emoji as an enlarged message', () {
      String emoticon(String name) =>
          '<img data-mx-emoticon src="mxc://localhost/$name" alt=":$name:" />';

      expect(isShortEmoticonOnlyHtmlForTesting(emoticon('a')), isTrue);
      expect(
        isShortEmoticonOnlyHtmlForTesting(
          '${emoticon('a')} 😀 ${emoticon('b')}',
        ),
        isTrue,
      );
      expect(
        isShortEmoticonOnlyHtmlForTesting(
          '${emoticon('a')}${emoticon('b')}${emoticon('c')}😀',
        ),
        isFalse,
      );
      expect(isShortEmoticonOnlyHtmlForTesting('${emoticon('a')} hi'), isFalse);
      expect(
        isShortEmoticonOnlyHtmlForTesting(
          '<img src="mxc://localhost/photo" alt="photo" />',
        ),
        isFalse,
      );
    });
  });
}
