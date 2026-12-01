import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/formatting/html_import.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/widgets/line_selection_highlight.dart';

import '../../support/message_documents.dart';

void main() {
  readHtmlWithoutDocuments();
  richHtmlTests();

  testWidgets('every selectable paragraph of a message highlights its '
      'selection by lines', (tester) async {
    await _pumpMessageText(
      tester,
      text: 'fallback',
      formattedText:
          '<p>uptime \u8fd9\u4e48\u9ad8 x<sup>2</sup> <code>y</code></p>'
          '<blockquote>quoted</blockquote>'
          '<pre><code>code</code></pre>'
          '<details>hidden</details>',
      scope: 'lines',
      selectable: true,
    );

    final selectable = tester
        .renderObjectList<RenderParagraph>(
          find.descendant(
            of: find.byType(SelectionArea),
            matching: find.byType(RichText),
          ),
        )
        .where((paragraph) => paragraph.registrar != null)
        .toList();
    final highlighted = {
      for (final highlight
          in tester.renderObjectList<RenderLineSelectionHighlight>(
            find.byWidgetPredicate(
              (widget) =>
                  widget.runtimeType.toString() == '_LineSelectionPaint',
            ),
          ))
        highlight.paragraph,
    };

    expect(selectable.length, greaterThanOrEqualTo(3));
    expect(highlighted, containsAll(selectable));
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('mentions use the foreground paired with their pill', (
    tester,
  ) async {
    final theme = ThemeData(colorSchemeSeed: const Color(0xFF1976D2));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        theme: theme,
        home: Scaffold(
          body: messageTextForTesting(
            text: 'unused',
            formattedText:
                '<a href="https://matrix.to/#/@ann:localhost">Ann</a> hello',
            style: const TextStyle(color: Color(0xFF123456)),
          ),
        ),
      ),
    );

    final colors = <String, Color?>{};
    tester.widget<RichText>(find.byType(RichText).first).text.visitChildren((
      span,
    ) {
      if (span case TextSpan(:final text?, :final style)) {
        colors[text.trim()] = style?.color;
      }
      return true;
    });

    expect(colors['Ann'], theme.colorScheme.onPrimaryContainer);
    expect(colors['hello'], isNot(theme.colorScheme.onPrimaryContainer));
  });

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

    test('a line break in the source after <br /> adds no space', () {
      expect(
        parseMessageHtmlForTesting('<p>line one<br />\nline two</p>'),
        'line one\nline two',
      );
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

  group('Malformed Matrix HTML', () {
    test('keeps a bare < and > in text', () {
      expect(parseMessageHtmlForTesting('1 < 2 and 3 > 2'), '1 < 2 and 3 > 2');
    });

    test('ignores a comment containing >', () {
      expect(parseMessageHtmlForTesting('a<!-- x > y -->b'), 'ab');
    });

    test('closes unclosed paragraphs and list items', () {
      expect(parseMessageHtmlForTesting('<p>one<p>two'), 'one\n\ntwo');
      expect(
        parseMessageHtmlForTesting('<ol><li>one<li>two</ol>after'),
        '1. one\n2. two\n\nafter',
      );
    });

    test('keeps the text of misnested formatting', () {
      expect(parseMessageHtmlForTesting('<b>x<i>y</b>z</i>'), 'xyz');
    });

    test('reads upper-case tags and unquoted attributes', () {
      expect(parseMessageHtmlForTesting('<B>x</B><BR>y'), 'x\ny');
      expect(
        parseMessageHtmlLinksForTesting('<A HREF=https://example.com/>e</A>'),
        [('e', 'https://example.com/')],
      );
    });

    test('decodes entities in a spoiler reason', () {
      expect(
        parseMessageSpoilersForTesting(
          '<span data-mx-spoiler="a &amp; b">x</span>',
        ),
        [(text: 'x', reason: 'a & b')],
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
      AppFonts? fonts,
    }) async {
      final theme = ThemeData(
        colorSchemeSeed: Colors.indigo,
        extensions: [?fonts],
      );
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
      expect(styles['link']!.decoration, TextDecoration.none);
      expect(styles['link']!.color, onPrimary);
      expect(_paragraphPainter(tester), paints..rect(color: onPrimary));
    });

    testWidgets('shows nothing of a body whose HTML came out empty', (
      tester,
    ) async {
      final styles = await pumpSpanStyles(
        tester,
        text: 'alert(1)',
        formattedText: '',
        styleFor: (theme) => theme.textTheme.bodyMedium!,
      );

      expect(styles.keys.join(), isNot(contains('alert')));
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

    testWidgets('sets code in the monospace font, CJK on its fallback', (
      tester,
    ) async {
      const fonts = AppFonts(
        emoji: 'Noto Color Emoji',
        monospace: 'DejaVu Sans Mono',
        monospaceFallback: ['Noto Sans Mono CJK SC'],
      );
      final styles = await pumpSpanStyles(
        tester,
        text: 'run x = 1 then y',
        formattedText:
            'run <code>x = 变量</code> then<pre><code>y = 1\n</code></pre>',
        styleFor: (theme) => theme.textTheme.bodyMedium!,
        fonts: fonts,
      );
      const codeFallback = ['Noto Sans Mono CJK SC', 'Noto Color Emoji'];

      for (final code in ['x = 变量', 'y = 1']) {
        final style = styles.entries
            .firstWhere((entry) => entry.key.contains(code))
            .value;
        expect(style?.fontFamily, 'DejaVu Sans Mono', reason: code);
        expect(style?.fontFamilyFallback, codeFallback, reason: code);
      }
      expect(styles['run ']?.fontFamily, isNot('DejaVu Sans Mono'));
      expect(styles['run ']?.fontFamilyFallback, isNot(codeFallback));
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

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
      expect(_paragraphPainter(tester), paints..rect(color: primary));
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

      expect(styles['https://matrix.org']!.decoration, TextDecoration.none);
      expect(_paragraphPainter(tester), paints..rect(color: onPrimary));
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

      expect(
        _paragraphPainter(tester),
        paints
          ..rect()
          ..rect(),
      );
      for (final text in ['room', 'event']) {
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

    test('hides a code block wrapped in a spoiler', () {
      for (final html in [
        '<span data-mx-spoiler><pre><code>secret\nsecond</code></pre></span>',
        '<span data-mx-spoiler=""><pre><code>secret\nsecond\n</code></pre>'
            '</span>',
      ]) {
        expect(
          parseMessageSpoilersForTesting(html).single.text.trim(),
          'secret\nsecond',
          reason: html,
        );
      }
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
      expect(
        tester.widget<ImageFiltered>(find.byType(ImageFiltered)).enabled,
        isFalse,
      );

      await tester.tap(find.byType(SizedBox).last);
      expect(opened, 1);
    });

    Future<void> pumpSpoilerMedia(
      WidgetTester tester, {
      required String messageId,
      bool reducedMotion = false,
    }) => tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: reducedMotion),
            child: Scaffold(
              body: Center(
                child: mediaSpoilerCoverForTesting(
                  messageId: messageId,
                  isSpoiler: true,
                  child: const _MediaStandIn(),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    Finder coverPicture() => find.byType(RawImage);

    double coverPictureOpacity(WidgetTester tester) => tester
        .widget<FadeTransition>(
          find
              .ancestor(
                of: coverPicture(),
                matching: find.byType(FadeTransition),
              )
              .first,
        )
        .opacity
        .value;

    testWidgets('revealed spoiler media fades its cover away over a short '
        'step, with the blur taken as it was and the media kept', (
      tester,
    ) async {
      await pumpSpoilerMedia(tester, messageId: 'fading-media');
      final media = tester.state(find.byType(_MediaStandIn));
      expect(coverPicture(), findsNothing);

      await tester.tap(find.byType(Chip));
      await tester.pump();
      expect(
        tester.widget<ImageFiltered>(find.byType(ImageFiltered)).enabled,
        isFalse,
      );
      expect(find.byType(Chip), findsNothing);
      expect(coverPicture(), findsOneWidget);
      expect(coverPictureOpacity(tester), 1);

      await tester.pump(const Duration(milliseconds: 100));
      expect(coverPictureOpacity(tester), inExclusiveRange(0, 1));
      expect(tester.state(find.byType(_MediaStandIn)), same(media));

      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 1));
      expect(coverPicture(), findsNothing);
      expect(tester.state(find.byType(_MediaStandIn)), same(media));
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('revealed spoiler media shows at once under reduced motion', (
      tester,
    ) async {
      await pumpSpoilerMedia(
        tester,
        messageId: 'reduced-media',
        reducedMotion: true,
      );

      await tester.tap(find.byType(Chip));
      await tester.pump();

      expect(find.byType(Chip), findsNothing);
      expect(coverPicture(), findsNothing);
      expect(
        tester.widget<ImageFiltered>(find.byType(ImageFiltered)).enabled,
        isFalse,
      );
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

/// Media that keeps a state of its own, to tell it apart from media built
/// anew.
class _MediaStandIn extends StatefulWidget {
  const _MediaStandIn();

  @override
  State<_MediaStandIn> createState() => _MediaStandInState();
}

class _MediaStandInState extends State<_MediaStandIn> {
  @override
  Widget build(BuildContext context) => const SizedBox(width: 200, height: 120);
}

class _RecordingLinkHandler implements MatrixLinkHandler {
  final opened = <MatrixLink>[];

  @override
  void openRoomLink(MatrixRoomLink link) => opened.add(link);

  @override
  void openUserLink(MatrixUserLink link) => opened.add(link);
}

Future<void> _pumpMessageText(
  WidgetTester tester, {
  required String text,
  String? formattedText,
  String? scope,
  bool selectable = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            child: Builder(
              builder: (context) => messageTextForTesting(
                text: text,
                formattedText: formattedText,
                style: Theme.of(context).textTheme.bodyMedium!,
                spoilerScope: scope,
                message: scope == null
                    ? null
                    : ChatMessage(
                        id: scope,
                        eventId: '\$$scope',
                        senderId: '@erin:localhost',
                        senderName: 'Erin',
                        body: text,
                        formattedBody: formattedText,
                        timestamp: DateTime(2026),
                      ),
                selectable: selectable,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

Finder _richText(String text) => find.text(text, findRichText: true);

/// The decoration painter of the first paragraph, which draws underlines.
RenderObject _paragraphPainter(WidgetTester tester) => tester.renderObject(
  find
      .ancestor(
        of: find.byType(RichText).first,
        matching: find.byType(CustomPaint),
      )
      .first,
);

void richHtmlTests() {
  group('Plain-text messages', () {
    testWidgets('show "> " lines as typed instead of as a quote', (
      tester,
    ) async {
      await _pumpMessageText(tester, text: '> quoted\nreply');

      expect(_richText('> quoted\nreply'), findsOneWidget);
    });
  });

  group('Details', () {
    const html =
        '<p>before</p><details><summary>Spoiler-free <b>summary</b>'
        '</summary><p>hidden body</p></details><p>after</p>';

    testWidgets('start collapsed and expand when the summary is tapped', (
      tester,
    ) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: html,
        scope: 'details-tap',
        selectable: true,
      );

      expect(_richText('Spoiler-free summary'), findsOneWidget);
      expect(_richText('hidden body'), findsNothing);
      expect(_richText('before'), findsOneWidget);
      expect(_richText('after'), findsOneWidget);

      await tester.tap(_richText('Spoiler-free summary'));
      await tester.pumpAndSettle();
      expect(_richText('hidden body'), findsOneWidget);

      await tester.tap(_richText('Spoiler-free summary'));
      await tester.pumpAndSettle();
      expect(_richText('hidden body'), findsNothing);
    }, variant: TargetPlatformVariant.all());

    testWidgets('stay expanded when the message is rebuilt', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: html,
        scope: 'details-rebuild',
      );
      await tester.tap(_richText('Spoiler-free summary'));
      await tester.pumpAndSettle();

      await tester.pumpWidget(const SizedBox());
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: html,
        scope: 'details-rebuild',
      );
      expect(_richText('hidden body'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: html,
        scope: 'details-other',
      );
      expect(_richText('hidden body'), findsNothing);
    });

    testWidgets('toggle from the keyboard and report their state', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await _pumpMessageText(tester, text: 'fallback', formattedText: html);

      expect(
        tester.getSemantics(find.byType(InkWell)),
        matchesSemantics(
          isButton: true,
          hasExpandedState: true,
          isExpanded: false,
          hasTapAction: true,
          isFocusable: true,
          hasFocusAction: true,
          label: 'Spoiler-free summary',
        ),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(_richText('hidden body'), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(InkWell)),
        isSemantics(isExpanded: true),
      );
      semantics.dispose();
    });

    testWidgets('fall back to a generic summary', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: '<details><p>body only</p></details>',
      );

      expect(find.text('Details'), findsOneWidget);
      expect(_richText('body only'), findsNothing);
    });

    testWidgets('keep links in the body tappable', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText:
            '<details><summary>s</summary>'
            '<a href="https://matrix.to/#/!room:localhost">room</a>'
            '</details>',
      );
      await tester.tap(_richText('s'));
      await tester.pumpAndSettle();

      final richText = tester.widget<RichText>(_richText('room'));
      TextSpan? link;
      richText.text.visitChildren((span) {
        if (span is TextSpan && span.text == 'room') link = span;
        return true;
      });
      expect(link!.recognizer, isA<TapGestureRecognizer>());
    });
  });

  group('Nested quotes', () {
    double leftOf(WidgetTester tester, String text) =>
        tester.getTopLeft(_richText(text)).dx;

    testWidgets('indent each level up to a cap', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText:
            '<blockquote>one<blockquote>two<blockquote>three<blockquote>four'
            '<blockquote>five<blockquote>six<blockquote>seven'
            '</blockquote></blockquote></blockquote></blockquote>'
            '</blockquote></blockquote></blockquote>after',
      );

      final lefts = [
        for (final level in [
          'one',
          'two',
          'three',
          'four',
          'five',
          'six',
          'seven',
        ])
          leftOf(tester, level),
      ];
      for (var level = 1; level < 5; level++) {
        expect(lefts[level], greaterThan(lefts[level - 1]));
      }
      expect(lefts[5], lefts[4]);
      expect(lefts[6], lefts[4]);
      expect(leftOf(tester, 'after'), lessThan(lefts[0]));
    });

    testWidgets('indent Markdown quotes', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText:
            '<blockquote>\n<p>outer</p>\n<blockquote>\n<p>middle</p>\n'
            '<blockquote>\n<p>inner</p>\n</blockquote>\n</blockquote>\n'
            '</blockquote>\n',
      );

      expect(leftOf(tester, 'middle'), greaterThan(leftOf(tester, 'outer')));
      expect(leftOf(tester, 'inner'), greaterThan(leftOf(tester, 'middle')));
    });

    testWidgets('lay out as deep as the budget allows', (tester) async {
      String nested(int depth) =>
          '${'<blockquote>' * depth}innermost${'</blockquote>' * depth}';

      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: nested(100),
      );
      expect(_richText('innermost'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('show the plain body when nested past the budget', (
      tester,
    ) async {
      final overBudget =
          'before <span data-mx-spoiler>hidden</span> '
          '${'<blockquote>' * 5000}innermost';
      // Once parsed and once from the cache.
      for (var shown = 0; shown < 2; shown++) {
        await _pumpMessageText(
          tester,
          text: 'the plain body',
          formattedText: overBudget,
        );

        expect(_richText('the plain body'), findsOneWidget);
        expect(find.textContaining('hidden', findRichText: true), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      }
    });

    test('have no blocks, text or images of their own past the budget', () {
      final overBudget =
          '<table><tr><td>${'cell ' * 40}</table>'
          '<img data-mx-emoticon src="mxc://localhost/a" alt=":a:">'
          '${'<blockquote>' * 5000}innermost';
      final cache = MessageDocumentCache.instance;

      expect(cache.estimatedText(overBudget), isNull);
      expect(cache.hasBlocks(overBudget), isFalse);
      expect(cache.additionalEstimatedHeight(overBudget), 0);
      expect(importHtml(overBudget).images, isEmpty);

      const withinBudget =
          '<table><tr><td>cell</table>'
          '<img data-mx-emoticon src="mxc://localhost/a" alt=":a:">';
      expect(cache.estimatedText(withinBudget), isNotNull);
      expect(cache.hasBlocks(withinBudget), isTrue);
      expect(cache.additionalEstimatedHeight(withinBudget), greaterThan(0));
      expect(importHtml('<p>$withinBudget</p>').images, hasLength(1));
    });

    test('ignore quotes inside the reply fallback', () {
      // Only the dropped fallback nests quotes, so the message stays a single
      // paragraph.
      expect(
        parseMessageHtmlForTesting(
          '<mx-reply><blockquote><blockquote>old</blockquote></blockquote>'
          '</mx-reply><blockquote>quote</blockquote>answer',
        ),
        'quote\n\nanswer',
      );
    });
  });

  group('Superscript, subscript and dividers', () {
    test('keep the script text in the message text', () {
      expect(parseMessageHtmlForTesting('E=mc<sup>2</sup>'), 'E=mc2');
      expect(parseMessageHtmlForTesting('H<sub>2</sub>O'), 'H2O');
    });

    testWidgets('raise superscripts and lower subscripts', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: 'x<sup>up</sup> y<sub>down</sub> z',
      );

      final paragraph = find.byWidgetPredicate(
        (widget) =>
            widget is RichText && widget.text.toPlainText().startsWith('x'),
      );
      final base = tester.getCenter(paragraph).dy;
      final up = tester.getRect(_richText('up'));
      final down = tester.getRect(_richText('down'));
      final baseHeight = tester.getSize(paragraph).height;
      expect(up.center.dy, lessThan(base));
      expect(down.center.dy, greaterThan(base));
      expect(up.height, lessThan(baseHeight));
    });

    testWidgets('keep a link inside a superscript tappable', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: 'note<sup><a href="https://example.org">1</a></sup>',
      );

      final richText = tester.widget<RichText>(_richText('1'));
      TextSpan? link;
      richText.text.visitChildren((span) {
        if (span is TextSpan && span.text == '1') link = span;
        return true;
      });
      expect(link!.recognizer, isA<TapGestureRecognizer>());
    });

    test('put a divider on its own line between blocks', () {
      const html = '<p>above</p><hr><p>below</p>';

      expect(parseMessageHtmlForTesting(html), 'above\n\nbelow');
      expect(parseMessageHorizontalRulesForTesting(html), [6]);
      expect(parseMessageHtmlForTesting('a<hr/>b'), 'a\n\nb');
      expect(parseMessageHorizontalRulesForTesting('a<hr/>b'), [2]);
    });

    testWidgets('paint the divider across the paragraph', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText: '<p>above the line</p><hr><p>below</p>',
      );

      final paragraph = _richText('above the line\n\nbelow');
      final painted = find
          .ancestor(of: paragraph, matching: find.byType(CustomPaint))
          .first;
      final lineY =
          tester.getCenter(paragraph).dy - tester.getTopLeft(painted).dy;
      expect(
        tester.renderObject(painted),
        paints..something((method, arguments) {
          if (method != #drawLine) return false;
          final start = arguments[0] as Offset;
          final end = arguments[1] as Offset;
          return start.dx == 0 &&
              (start.dy - lineY).abs() < 0.5 &&
              (end.dx - tester.getSize(paragraph).width).abs() < 0.5 &&
              end.dy == start.dy;
        }),
      );
    });

    test('give a trailing, standalone or repeated divider its own line', () {
      expect(parseMessageHtmlForTesting('<p>above</p><hr>'), 'above\n');
      expect(parseMessageHorizontalRulesForTesting('<p>above</p><hr>'), [6]);
      expect(parseMessageHtmlForTesting('<hr>'), '');
      expect(parseMessageHorizontalRulesForTesting('<hr>'), [0]);
      expect(parseMessageHtmlForTesting('<hr><hr>'), '\n');
      expect(parseMessageHorizontalRulesForTesting('<hr><hr>'), [0, 1]);
      const between = '<p>a</p><hr><hr><p>b</p>';
      expect(parseMessageHtmlForTesting(between), 'a\n\n\nb');
      expect(parseMessageHorizontalRulesForTesting(between), [2, 3]);
    });

    PaintPattern paintsDividerBelow(double top) =>
        paints..something((method, arguments) {
          if (method != #drawLine) return false;
          final start = arguments[0] as Offset;
          final end = arguments[1] as Offset;
          return start.dy == end.dy && start.dy > top && end.dx > start.dx;
        });

    testWidgets('paint a divider that ends the message below its text and '
        'above the footer space', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 360,
                child: Builder(
                  builder: (context) => messageTextForTesting(
                    text: 'fallback',
                    formattedText: '<p>above</p><hr>',
                    style: Theme.of(context).textTheme.bodyMedium!,
                    trailingInset: 40,
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final paragraph = find.byType(RichText).first;
      final lineHeight = tester
          .renderObject<RenderParagraph>(paragraph)
          .getFullHeightForCaret(const TextPosition(offset: 0));
      expect(
        tester.renderObject(
          find
              .ancestor(of: paragraph, matching: find.byType(CustomPaint))
              .first,
        ),
        paintsDividerBelow(lineHeight),
      );
      final placeholderTop = tester
          .getTopLeft(
            find.byWidgetPredicate(
              (widget) => widget is SizedBox && widget.width == 40,
            ),
          )
          .dy;
      expect(
        placeholderTop - tester.getTopLeft(paragraph).dy,
        greaterThan(lineHeight * 1.5),
      );
    });

    testWidgets('paint a standalone divider', (tester) async {
      await _pumpMessageText(tester, text: 'fallback', formattedText: '<hr>');

      final paragraph = find.byType(RichText).first;
      expect(
        tester.renderObject(
          find
              .ancestor(of: paragraph, matching: find.byType(CustomPaint))
              .first,
        ),
        paintsDividerBelow(0),
      );
    });

    testWidgets('paint a divider after nested quotes', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText:
            '<blockquote>a<blockquote>b</blockquote></blockquote><hr>',
      );

      final dividers = find.byWidgetPredicate(
        (widget) =>
            widget is CustomPaint &&
            widget.painter.runtimeType.toString() ==
                '_MessageParagraphDecorationPainter',
      );
      expect(tester.renderObject(dividers.last), paintsDividerBelow(0));
      expect(
        tester.getTopLeft(dividers.last).dy,
        greaterThan(tester.getBottomLeft(_richText('b')).dy),
      );
    });
  });

  group('Blocks inside a spoiler', () {
    TextSpan spanOf(WidgetTester tester, String text) {
      TextSpan? found;
      for (final richText in tester.widgetList<RichText>(
        find.byType(RichText),
      )) {
        richText.text.visitChildren((span) {
          if (span is TextSpan && span.text == text) found ??= span;
          return true;
        });
      }
      return found!;
    }

    bool isHidden(TextSpan span) => span.style?.color?.a == 0;

    testWidgets('keep nested quotes hidden and unselectable', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText:
            '<span data-mx-spoiler><blockquote>outer'
            '<blockquote>secret</blockquote></blockquote></span>',
        selectable: true,
      );

      expect(isHidden(spanOf(tester, 'outer')), isTrue);
      expect(isHidden(spanOf(tester, 'secret')), isTrue);
      expect(
        find.ancestor(
          of: find.byWidgetPredicate(
            (widget) =>
                widget is RichText &&
                widget.text.toPlainText(includeSemanticsLabels: false) ==
                    'secret',
          ),
          matching: find.byType(SelectionContainer),
        ),
        findsWidgets,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('keep a summary and its body hidden', (tester) async {
      await _pumpMessageText(
        tester,
        text: 'fallback',
        formattedText:
            '<span data-mx-spoiler="plot"><details><summary>title</summary>'
            '<p>secret</p></details></span>',
        scope: 'spoiler-details',
      );

      expect(isHidden(spanOf(tester, 'title')), isTrue);
      expect(find.textContaining('(plot)', findRichText: true), findsOneWidget);

      await tester.tap(find.byIcon(Icons.arrow_right));
      await tester.pumpAndSettle();
      expect(isHidden(spanOf(tester, 'secret')), isTrue);
    });
  });

  group('Expanded details', () {
    ChatMessage message(
      String id, {
      String? eventId,
      String? transactionId,
      required String html,
    }) => ChatMessage(
      id: id,
      eventId: eventId,
      transactionId: transactionId,
      senderId: '@erin:localhost',
      senderName: 'Erin',
      body: 'fallback',
      formattedBody: html,
      timestamp: DateTime(2026),
    );

    Future<void> pumpMessages(
      WidgetTester tester,
      List<ChatMessage> messages,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final message in messages)
                    messageTextForTesting(
                      text: message.body,
                      formattedText: message.formattedBody,
                      style: Theme.of(context).textTheme.bodyMedium!,
                      message: message,
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    const html = '<details><summary>Notes</summary><p>body</p></details>';

    testWidgets('follow a toggle of the same event in another timeline', (
      tester,
    ) async {
      await pumpMessages(tester, [
        message('room-item', eventId: r'$shared', html: html),
        message('thread-item', eventId: r'$shared', html: html),
      ]);

      await tester.tap(_richText('Notes').first);
      await tester.pumpAndSettle();
      expect(_richText('body'), findsNWidgets(2));

      await tester.tap(_richText('Notes').last);
      await tester.pumpAndSettle();
      expect(_richText('body'), findsNothing);
    });

    testWidgets('keep a local echo expanded once its event id is known', (
      tester,
    ) async {
      await pumpMessages(tester, [
        message('echo', transactionId: 'txn-1', html: html),
      ]);
      await tester.tap(_richText('Notes'));
      await tester.pumpAndSettle();

      await pumpMessages(tester, [
        message('echo', eventId: r'$sent', transactionId: 'txn-1', html: html),
        message('elsewhere', eventId: r'$sent', html: html),
      ]);
      expect(_richText('body'), findsNWidgets(2));
    });

    testWidgets('do not open content an edit put in place of open details', (
      tester,
    ) async {
      await pumpMessages(tester, [
        message('edited', eventId: r'$edited', html: html),
      ]);
      await tester.tap(_richText('Notes'));
      await tester.pumpAndSettle();

      await pumpMessages(tester, [
        message(
          'edited',
          eventId: r'$edited',
          html: '<details><summary>New</summary><p>new body</p></details>$html',
        ),
      ]);
      expect(_richText('new body'), findsNothing);
      expect(_richText('body'), findsOneWidget);

      await pumpMessages(tester, [
        message(
          'edited',
          eventId: r'$edited',
          html: '<details><summary>Notes</summary><p>changed</p></details>',
        ),
      ]);
      expect(_richText('changed'), findsNothing);
    });
  });
}
