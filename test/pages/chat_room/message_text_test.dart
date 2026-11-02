import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/theme/app_fonts.dart';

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

    test('decodes the alt text fallback only once', () {
      const html = '<img src="https://example.org/x.png" alt="&amp;#65;" />';

      expect(parseMessageHtmlForTesting(html), '&#65;');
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

  group('Matrix HTML entities', () {
    test('decodes each entity once, including numeric ones', () {
      expect(
        parseMessageHtmlForTesting(
          '&amp;quot; &amp;lt;b&amp;gt; &#8212; &#x2603; &hellip;',
        ),
        '&quot; &lt;b&gt; — ☃ …',
      );
    });

    test('keeps non-breaking spaces while collapsing whitespace', () {
      expect(parseMessageHtmlForTesting('a \n &nbsp; b'), 'a \u00a0 b');
    });

    test('decodes entities in link targets', () {
      expect(
        parseMessageHtmlLinksForTesting(
          '<a href="https://example.com/?a=1&amp;b=2&#38;c=3">query</a>',
        ),
        [('query', 'https://example.com/?a=1&b=2&c=3')],
      );
    });

    test('checks the link scheme after decoding', () {
      expect(
        parseMessageHtmlLinksForTesting(
          '<a href="javascript&#58;alert(1)">a</a> '
          '<a href="&#x6A;avascript:alert(1)">b</a> '
          '<a href="data&colon;text/html,x">c</a> '
          '<a href="file&#58;///etc/passwd">d</a>',
        ),
        isEmpty,
      );
    });
  });

  group('Matrix HTML dropped content', () {
    test('drops script and style elements with their content', () {
      expect(
        parseMessageHtmlForTesting(
          'a<script>alert("<b>x</b>")</script>'
          '<STYLE type="text/css">p { color: red }</STYLE>b',
        ),
        'ab',
      );
    });

    test('drops an unterminated script up to the end', () {
      expect(parseMessageHtmlForTesting('kept<script>alert(1)'), 'kept');
    });

    test('drops the reply fallback with everything nested in it', () {
      expect(
        parseMessageHtmlForTesting(
          '<mx-reply><blockquote><a href="https://matrix.to/#/!r/\$e">'
          'In reply to</a> <b>quoted</b></blockquote></mx-reply>answer',
        ),
        'answer',
      );
    });

    test('keeps the content of other unknown elements', () {
      expect(parseMessageHtmlForTesting('<details>kept</details>'), 'kept');
    });
  });

  group('Message text decorations', () {
    const formattedBody =
        '<del>Monday</del> plan: <strong>bold</strong> and a '
        '<a href="https://matrix.org">link</a>';

    Future<Map<String, TextStyle?>> pumpSpanStyles(
      WidgetTester tester, {
      required String text,
      String? formattedText,
      required TextStyle Function(ThemeData theme) styleFor,
      Color? Function(ThemeData theme)? linkColorFor,
    }) async {
      final theme = ThemeData(colorSchemeSeed: Colors.indigo);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          theme: theme,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                final resolvedTheme = Theme.of(context);
                return messageTextForTesting(
                  text: text,
                  formattedText: formattedText,
                  style: styleFor(resolvedTheme),
                  linkColor: linkColorFor?.call(resolvedTheme),
                );
              },
            ),
          ),
        ),
      );
      final richText = tester.widget<RichText>(find.byType(RichText).first);
      final styles = <String, TextStyle?>{};
      richText.text.visitChildren((span) {
        if (span is TextSpan && span.text != null) {
          styles[span.text!] = span.style;
        }
        return true;
      });
      return styles;
    }

    TextStyle outgoingStyle(ThemeData theme) => theme.textTheme.bodyMedium!
        .copyWith(color: theme.colorScheme.onPrimary);

    testWidgets('strokes decorations in the recolored text color', (
      tester,
    ) async {
      final styles = await pumpSpanStyles(
        tester,
        text: 'Monday plan: bold and a link',
        formattedText: formattedBody,
        styleFor: outgoingStyle,
      );
      final onPrimary = ThemeData(colorSchemeSeed: Colors.indigo)
          .colorScheme
          .onPrimary;

      expect(styles['Monday']!.decoration, TextDecoration.lineThrough);
      expect(styles['Monday']!.decorationColor, onPrimary);
      expect(styles['Monday']!.decorationThickness, greaterThan(1));
      expect(styles['link']!.decoration, TextDecoration.underline);
      expect(styles['link']!.color, onPrimary);
      expect(styles['link']!.decorationColor, onPrimary);
    });

    testWidgets('puts an emoji split by formatting on the emoji font', (
      tester,
    ) async {
      final styles = await pumpSpanStyles(
        tester,
        text: '❤\uFE0F ok',
        formattedText: '<strong>❤</strong>\uFE0F ok',
        styleFor: (theme) => theme.textTheme.bodyMedium!,
      );
      final emojiFamily = AppFonts.platformDefault().emoji;

      expect(styles['❤']!.fontFamily, emojiFamily);
      expect(styles['\uFE0F']!.fontFamily, emojiFamily);
      expect(styles[' ok']?.fontFamily, isNot(emojiFamily));
    });

    testWidgets('colors HTML links with the given link color', (tester) async {
      final styles = await pumpSpanStyles(
        tester,
        text: 'Monday plan: bold and a link',
        formattedText: formattedBody,
        styleFor: (theme) => theme.textTheme.bodyMedium!,
        linkColorFor: (theme) => theme.colorScheme.primary,
      );
      final primary = ThemeData(colorSchemeSeed: Colors.indigo)
          .colorScheme
          .primary;

      expect(styles['link']!.color, primary);
      expect(styles['link']!.decoration, TextDecoration.underline);
      expect(styles['link']!.decorationColor, primary);
      expect(styles['bold']!.color, isNot(primary));
    });

    testWidgets('applies the colors the sender picked', (tester) async {
      final styles = await pumpSpanStyles(
        tester,
        text: 'red blue marked plain',
        formattedText:
            '<font color="#d32f2f">red</font> '
            '<span data-mx-color="#15C">blue</span> '
            '<font data-mx-color="#000000" data-mx-bg-color="#ffeb3b">'
            'marked</font> '
            '<span color="#d32f2f" data-mx-color="red">plain</span>',
        styleFor: (theme) => theme.textTheme.bodyMedium!,
      );

      expect(styles['red']!.color, const Color(0xFFD32F2F));
      expect(styles['blue']!.color, const Color(0xFF1155CC));
      expect(styles['marked']!.color, const Color(0xFF000000));
      expect(styles['marked']!.backgroundColor, const Color(0xFFFFEB3B));
      expect(styles['plain']?.color, isNot(const Color(0xFFD32F2F)));
    });

    testWidgets('underlines plain-text URLs in the link color', (tester) async {
      final styles = await pumpSpanStyles(
        tester,
        text: 'See https://matrix.org now',
        styleFor: outgoingStyle,
      );
      final onPrimary = ThemeData(colorSchemeSeed: Colors.indigo)
          .colorScheme
          .onPrimary;

      expect(
        styles['https://matrix.org']!.decoration,
        TextDecoration.underline,
      );
      expect(styles['https://matrix.org']!.decorationColor, onPrimary);
    });
  });

  group('Message footer space', () {
    const inset = 48.0;

    Future<(double, Rect)> pumpLastLineAndFooter(
      WidgetTester tester,
      String formattedText,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: messageTextForTesting(
                text: 'unused',
                formattedText: formattedText,
                style: const TextStyle(fontSize: 14),
                trailingInset: inset,
              ),
            ),
          ),
        ),
      );
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byType(RichText).first,
      );
      final text = paragraph.text.toPlainText();
      final lastCharacter = text.lastIndexOf('}');
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(
          baseOffset: lastCharacter,
          extentOffset: lastCharacter + 1,
        ),
      );
      final textBottom =
          paragraph.localToGlobal(Offset.zero).dy +
          boxes.map((box) => box.bottom).reduce(math.max);
      final footer = tester.getRect(
        find.byWidgetPredicate(
          (widget) => widget is SizedBox && widget.width == inset,
        ),
      );
      return (textBottom, footer);
    }

    testWidgets('moves below a code block that ends the message', (
      tester,
    ) async {
      final (codeBottom, footer) = await pumpLastLineAndFooter(
        tester,
        '<p>Code:</p><pre><code>fn main() {\n}\n</code></pre>',
      );

      expect(footer.top, greaterThanOrEqualTo(codeBottom));
    });

    testWidgets('stays on the last line of other text', (tester) async {
      final (textBottom, footer) = await pumpLastLineAndFooter(
        tester,
        '<pre><code>{}</code></pre><p>after }</p>',
      );

      expect(footer.top, lessThan(textBottom));
    });
  });

  group('Matrix links', () {
    testWidgets('open room and event links in the app', (tester) async {
      final handler = _RecordingLinkHandler();
      MatrixLinkRouter.instance.attach(handler);
      addTearDown(() => MatrixLinkRouter.instance.detach(handler));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: messageTextForTesting(
              text: 'room event',
              formattedText:
                  '<a href="https://matrix.to/#/%23club%3Aexample.org">room</a> '
                  r'<a href="matrix:roomid/room:example.org/e/ev?via=example.org">event</a>',
              style: const TextStyle(fontSize: 14),
            ),
          ),
        ),
      );
      final spans = <String, TextSpan>{};
      tester.widget<RichText>(find.byType(RichText).first).text.visitChildren((
        span,
      ) {
        if (span is TextSpan && span.text != null) {
          spans[span.text!] = span;
        }
        return true;
      });

      for (final text in ['room', 'event']) {
        expect(spans[text]!.style!.decoration, TextDecoration.underline);
        (spans[text]!.recognizer! as TapGestureRecognizer).onTap!();
      }

      expect(handler.opened, const [
        MatrixRoomLink('#club:example.org'),
        MatrixRoomLink(
          '!room:example.org',
          eventId: r'$ev',
          via: ['example.org'],
        ),
      ]);
    });

    testWidgets('make valid plain-text matrix: URIs tappable', (tester) async {
      final handler = _RecordingLinkHandler();
      MatrixLinkRouter.instance.attach(handler);
      addTearDown(() => MatrixLinkRouter.instance.detach(handler));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: messageTextForTesting(
              text:
                  'join matrix:r/club:example.org, or MATRIX:roomid/room:a.org?via=b.org. '
                  'Not matrix:r/club nor notmatrix:r/x:y.org',
              style: const TextStyle(fontSize: 14),
            ),
          ),
        ),
      );
      final links = <String, TapGestureRecognizer>{};
      tester.widget<RichText>(find.byType(RichText).first).text.visitChildren((
        span,
      ) {
        if (span is TextSpan &&
            span.text != null &&
            span.recognizer is TapGestureRecognizer) {
          links[span.text!] = span.recognizer! as TapGestureRecognizer;
        }
        return true;
      });

      expect(links.keys, [
        'matrix:r/club:example.org',
        'MATRIX:roomid/room:a.org?via=b.org',
      ]);
      for (final recognizer in links.values) {
        recognizer.onTap!();
      }
      expect(handler.opened, const [
        MatrixRoomLink('#club:example.org'),
        MatrixRoomLink('!room:a.org', via: ['b.org']),
      ]);
    });
  });

  group('Spoilers', () {
    test('parses spoilers with nested formatting and reasons', () {
      const html =
          'Alice <span data-mx-spoiler>lived <strong>happily</strong></span> '
          "and <span data-mx-spoiler='ending of the book'>died</span>.";

      expect(
        parseMessageHtmlForTesting(html),
        'Alice lived happily and (ending of the book) died.',
      );
      expect(parseMessageSpoilersForTesting(html), [
        (text: 'lived happily', reason: ''),
        (text: 'died', reason: 'ending of the book'),
      ]);
    });

    test('accepts unquoted and empty spoiler attributes', () {
      expect(
        parseMessageSpoilersForTesting(
          '<span data-mx-spoiler="">a</span><span data-mx-spoiler=why>b</span>'
          '<span class="x">c</span>',
        ),
        [(text: 'a', reason: ''), (text: 'b', reason: 'why')],
      );
    });

    test('decodes the spoiler reason only once', () {
      const html = '<span data-mx-spoiler="&amp;#65;">x</span>';

      expect(parseMessageHtmlForTesting(html), '(&#65;) x');
      expect(parseMessageSpoilersForTesting(html), [
        (text: 'x', reason: '&#65;'),
      ]);
    });

    Future<void> pumpMessage(
      WidgetTester tester, {
      required String html,
      required String scope,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: Builder(
              builder: (context) => messageTextForTesting(
                text: 'fallback',
                formattedText: html,
                style: Theme.of(context).textTheme.bodyMedium!,
                spoilerScope: scope,
              ),
            ),
          ),
        ),
      );
    }

    Map<String, TextSpan> spansByText(WidgetTester tester) {
      final richText = tester.widget<RichText>(find.byType(RichText).first);
      final spans = <String, TextSpan>{};
      richText.text.visitChildren((span) {
        if (span is TextSpan && span.text != null) spans[span.text!] = span;
        return true;
      });
      return spans;
    }

    bool isHidden(TextSpan span) => span.style?.color?.a == 0;

    testWidgets('masks spoilers and reveals them one tap at a time', (
      tester,
    ) async {
      await pumpMessage(
        tester,
        html:
            'one <span data-mx-spoiler>first <b>bold</b></span> two '
            '<span data-mx-spoiler="why">second</span>',
        scope: 'reveal-test',
      );

      var spans = spansByText(tester);
      expect(isHidden(spans['first ']!), isTrue);
      expect(isHidden(spans['bold']!), isTrue);
      expect(isHidden(spans['second']!), isTrue);
      expect(isHidden(spans['(why) ']!), isFalse);
      expect(find.byType(SelectionContainer), findsOneWidget);

      (spans['bold']!.recognizer! as TapGestureRecognizer).onTap!();
      await tester.pump();

      spans = spansByText(tester);
      expect(isHidden(spans['first ']!), isFalse);
      expect(isHidden(spans['bold']!), isFalse);
      expect(spans['bold']!.style!.fontWeight, FontWeight.w700);
      expect(isHidden(spans['second']!), isTrue);

      (spans['second']!.recognizer! as TapGestureRecognizer).onTap!();
      await tester.pump();
      expect(isHidden(spansByText(tester)['second']!), isFalse);
      expect(find.byType(SelectionContainer), findsNothing);
    });

    testWidgets('keeps the revealed state when the message is rebuilt', (
      tester,
    ) async {
      const html = '<span data-mx-spoiler>kept</span>';
      await pumpMessage(tester, html: html, scope: 'rebuild-test');
      (spansByText(tester)['kept']!.recognizer! as TapGestureRecognizer)
          .onTap!();
      await tester.pump();

      await tester.pumpWidget(const SizedBox());
      await pumpMessage(tester, html: html, scope: 'rebuild-test');
      expect(isHidden(spansByText(tester)['kept']!), isFalse);

      await tester.pumpWidget(const SizedBox());
      await pumpMessage(tester, html: html, scope: 'other-message');
      expect(isHidden(spansByText(tester)['kept']!), isTrue);
    });

    testWidgets('hidden spoilers expose a reveal label to screen readers', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpMessage(
        tester,
        html: 'x <span data-mx-spoiler="ending of the book">secret</span>',
        scope: 'semantics-test',
      );

      final tree = tester
          .getSemantics(find.byType(RichText).first)
          .toStringDeep();
      expect(tree, contains('Spoiler: ending of the book, tap to reveal'));
      expect(tree, isNot(contains('secret')));
      semantics.dispose();
    });

    testWidgets('spoiler media is blurred and swallows taps until revealed', (
      tester,
    ) async {
      var opened = 0;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: Center(
              child: mediaSpoilerCoverForTesting(
                messageId: 'media-test',
                isSpoiler: true,
                reason: 'ending of the book',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => opened++,
                  child: const SizedBox(width: 200, height: 120),
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.byType(ImageFiltered), findsOneWidget);
      expect(find.text('Spoiler: ending of the book'), findsOneWidget);
      await tester.tap(find.byType(SizedBox).last, warnIfMissed: false);
      await tester.pump();
      expect(opened, 0);
      expect(find.byType(ImageFiltered), findsNothing);

      await tester.tap(find.byType(SizedBox).last);
      expect(opened, 1);
    });

    testWidgets('non-spoiler media is shown as is', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: mediaSpoilerCoverForTesting(
            messageId: 'plain-media',
            isSpoiler: false,
            child: const SizedBox(width: 10, height: 10),
          ),
        ),
      );
      expect(find.byType(ImageFiltered), findsNothing);
      expect(find.byType(Chip), findsNothing);
    });
  });
}

class _RecordingLinkHandler implements MatrixLinkHandler {
  final opened = <MatrixLink>[];

  @override
  void openRoomLink(MatrixRoomLink link) => opened.add(link);

  @override
  void openUserLink(MatrixUserLink link) => opened.add(link);
}
