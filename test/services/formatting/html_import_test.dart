import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/html_import.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/message_html.dart';

void main() {
  test('inline formats become spans', () {
    final imported = importFormattedBody(
      '<b>b</b> <em>i</em> <u>u</u> <s>s</s> <code>c</code> '
      '<a href="https://x.example/?a=1&amp;b=2">l</a>',
    )!;
    expect(imported.text.text, 'b i u s c l');
    expect(imported.text.spans, [
      const FormatSpan(TextFormat.bold, 0, 1),
      const FormatSpan(TextFormat.italic, 2, 3),
      const FormatSpan(TextFormat.underline, 4, 5),
      const FormatSpan(TextFormat.strikethrough, 6, 7),
      const FormatSpan(TextFormat.code, 8, 9),
      const FormatSpan(
        TextFormat.link,
        10,
        11,
        url: 'https://x.example/?a=1&b=2',
      ),
    ]);
  });

  test('entities and line breaks are decoded', () {
    final imported = importFormattedBody('a &lt;b&gt; &amp;&#39;&#x41;<br>c')!;
    expect(imported.text.text, "a <b> &'A\nc");
  });

  test('numeric entities outside Unicode do not break the import', () {
    final imported = importFormattedBody('a &#1114112; &#8212; b')!;
    expect(imported.text.text, 'a \ufffd — b');
  });

  test('mention pills come back as @name with their targets', () {
    final imported = importFormattedBody(
      '<strong>hi <a href="https://matrix.to/#/%40bob%3Alocalhost">Bob</a></strong>',
    )!;
    expect(imported.text.text, 'hi @Bob');
    expect(imported.text.spans, [const FormatSpan(TextFormat.bold, 0, 7)]);
    expect(imported.mentions, [
      const MentionTarget(userId: '@bob:localhost', displayName: 'Bob'),
    ]);
  });

  test('quotes, code blocks and paragraphs become lines', () {
    final imported = importFormattedBody(
      '<p>first</p>\n<p>second</p>\n<blockquote>\n<p>quoted</p>\n</blockquote>\n'
      '<pre><code class="language-dart">x\ny\n</code></pre>',
    )!;
    expect(imported.text.text, 'first\n\nsecond\nquoted\nx\ny');
    expect(imported.text.spans, [
      const FormatSpan(TextFormat.quote, 14, 20),
      const FormatSpan(TextFormat.code, 21, 24),
    ]);
  });

  test('reply fallbacks are dropped', () {
    final imported = importFormattedBody(
      '<mx-reply><blockquote>old</blockquote></mx-reply>new',
    )!;
    expect(imported.text.text, 'new');
    expect(imported.text.spans, isEmpty);
  });

  test('spoilers come back with their reasons', () {
    final imported = importFormattedBody(
      'a <span data-mx-spoiler>b <strong>c</strong></span> '
      "<span data-mx-spoiler='the end'>d</span>",
    )!;
    expect(imported.text.text, 'a b c d');
    expect(imported.text.spans, [
      const FormatSpan(TextFormat.spoiler, 2, 5),
      const FormatSpan(TextFormat.bold, 4, 5),
      const FormatSpan(TextFormat.spoiler, 6, 7, reason: 'the end'),
    ]);
  });

  test('unsupported markup falls back', () {
    expect(importFormattedBody('<ul><li>x</li></ul>'), isNull);
    expect(importFormattedBody('<h1>x</h1>'), isNull);
    expect(importFormattedBody('<span data-mx-color="#f00">x</span>'), isNull);
    expect(importFormattedBody('<img src="mxc://a/b">'), isNull);
    expect(importFormattedBody(null), isNull);
  });

  test('composed messages import back to the same document', () {
    const bob = MentionTarget(userId: '@bob:localhost', displayName: 'Bob');
    final original = FormattedText(
      'intro @Bob\nquoted line\ncode\nblock\nend',
      [
        const FormatSpan(TextFormat.bold, 0, 5),
        const FormatSpan(TextFormat.link, 6, 10, url: 'https://x.example'),
        const FormatSpan(TextFormat.quote, 11, 22),
        const FormatSpan(TextFormat.italic, 11, 17),
        const FormatSpan(TextFormat.code, 23, 33),
      ],
    );
    final message = composeMessage(original, mentions: [bob]);
    final imported = importFormattedBody(message.formattedBody)!;
    expect(imported.text.text, original.text);
    expect(
      imported.text.spans,
      original.spans.where(
        (span) => span.format != TextFormat.link || span.start != 6,
      ),
    );
    expect(imported.mentions, [bob]);
  });

  test('custom emoticons come back as their shortcode', () {
    final imported = importFormattedBody(
      '<strong>hi <img data-mx-emoticon src="mxc://localhost/cat" '
      'alt=":cat:" title=":cat:" height="32" /></strong>',
    )!;
    expect(imported.text.text, 'hi :cat:');
    expect(imported.text.spans, [const FormatSpan(TextFormat.bold, 0, 8)]);
  });

  test('other images are not importable', () {
    expect(
      importFormattedBody('<img src="mxc://localhost/x" alt="x" />'),
      isNull,
    );
  });
}
