import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/message_html.dart';

const bob = MentionTarget(userId: '@bob:localhost', displayName: 'Bob');

void main() {
  group('rich text', () {
    test('unformatted text is sent as plain text only', () {
      final message = composeMessage(FormattedText('  just text \n'));
      expect(message.body, 'just text');
      expect(message.formattedBody, isNull);
      expect(message.mentionUserIds, isEmpty);
    });

    test('inline formats map to Matrix HTML tags', () {
      final message = composeMessage(
        FormattedText('b i u s c l', [
          const FormatSpan(TextFormat.bold, 0, 1),
          const FormatSpan(TextFormat.italic, 2, 3),
          const FormatSpan(TextFormat.underline, 4, 5),
          const FormatSpan(TextFormat.strikethrough, 6, 7),
          const FormatSpan(TextFormat.code, 8, 9),
          const FormatSpan(TextFormat.link, 10, 11, url: 'https://x.example'),
        ]),
      );
      expect(message.body, 'b i u s c l');
      expect(
        message.formattedBody,
        '<strong>b</strong> <em>i</em> <u>u</u> <del>s</del> '
        '<code>c</code> <a href="https://x.example">l</a>',
      );
    });

    test('text and link targets are escaped', () {
      final message = composeMessage(
        FormattedText('<b>&"\'', [
          const FormatSpan(TextFormat.link, 0, 7, url: 'https://x/?a=1&b="2"'),
        ]),
      );
      expect(
        message.formattedBody,
        '<a href="https://x/?a=1&amp;b=&quot;2&quot;">'
        '&lt;b&gt;&amp;&quot;&#39;</a>',
      );
    });

    test('overlapping spans nest without closing still-active tags', () {
      final message = composeMessage(
        FormattedText('abcdef', [
          const FormatSpan(TextFormat.bold, 0, 4),
          const FormatSpan(TextFormat.italic, 2, 6),
        ]),
      );
      expect(
        message.formattedBody,
        '<strong>ab<em>cd</em></strong><em>ef</em>',
      );
    });

    test('line breaks become <br> and stay inside spanning tags', () {
      final message = composeMessage(
        FormattedText('one\ntwo\nthree', [
          const FormatSpan(TextFormat.bold, 0, 7),
        ]),
      );
      expect(message.formattedBody, '<strong>one<br>two</strong><br>three');
    });

    test('monospace across lines becomes a code block', () {
      final message = composeMessage(
        FormattedText('run:\nfoo <x>\nbar\ndone', [
          const FormatSpan(TextFormat.code, 5, 16),
        ]),
      );
      expect(message.body, 'run:\nfoo <x>\nbar\ndone');
      expect(
        message.formattedBody,
        'run:<pre><code>foo &lt;x&gt;\nbar</code></pre>done',
      );
    });

    test('whitespace-only monospace never becomes a code block', () {
      final message = composeMessage(
        FormattedText('a \n b', [const FormatSpan(TextFormat.code, 1, 4)]),
      );
      expect(message.formattedBody, 'a<code> <br> </code>b');
    });

    test('quotes become blockquotes and "> " lines in the body', () {
      final message = composeMessage(
        FormattedText('intro\nfirst\nsecond\nreply', [
          const FormatSpan(TextFormat.quote, 6, 18),
          const FormatSpan(TextFormat.bold, 6, 11),
        ]),
      );
      expect(message.body, 'intro\n> first\n> second\nreply');
      expect(
        message.formattedBody,
        'intro<blockquote><strong>first</strong><br>second</blockquote>reply',
      );
    });

    test('typed "> " lines go out as plain text with Markdown off', () {
      final message = composeMessage(FormattedText('> not a quote\nok'));
      expect(message.body, '> not a quote\nok');
      expect(message.formattedBody, isNull);
    });
  });

  group('mentions', () {
    test('mentions alone produce pills', () {
      final message = composeMessage(
        FormattedText('hi @Bob!'),
        mentions: [bob],
      );
      expect(message.body, 'hi Bob!');
      expect(
        message.formattedBody,
        'hi <a href="https://matrix.to/#/@bob:localhost">Bob</a>!',
      );
      expect(message.mentionUserIds, ['@bob:localhost']);
    });

    test('mentions stay atomic inside formatting', () {
      final message = composeMessage(
        FormattedText('hey @Bob you', [
          // Bold starts in the middle of the mention.
          const FormatSpan(TextFormat.bold, 6, 12),
        ]),
        mentions: [bob],
      );
      expect(
        message.formattedBody,
        'hey <a href="https://matrix.to/#/@bob:localhost">Bob</a>'
        '<strong> you</strong>',
      );
    });

    test('mentions are not nested inside links', () {
      final message = composeMessage(
        FormattedText('see @Bob', [
          const FormatSpan(TextFormat.link, 0, 8, url: 'https://x.example'),
          const FormatSpan(TextFormat.italic, 0, 8),
        ]),
        mentions: [bob],
      );
      expect(
        message.formattedBody,
        '<a href="https://x.example"><em>see </em></a><em>'
        '<a href="https://matrix.to/#/@bob:localhost">Bob</a></em>',
      );
    });

    test('mentions inside code stay literal', () {
      final message = composeMessage(
        FormattedText('@Bob', [const FormatSpan(TextFormat.code, 0, 4)]),
        mentions: [bob],
      );
      expect(message.formattedBody, '<code>@Bob</code>');
      expect(message.mentionUserIds, isEmpty);
    });

    test('@room mentions the room with @room in both bodies', () {
      for (final markdown in [false, true]) {
        final message = composeMessage(
          FormattedText('@room lunch with @Bob'),
          mentions: const [MentionTarget.room(), bob],
          markdown: markdown,
        );
        expect(message.body, '@room lunch with Bob');
        expect(
          message.formattedBody,
          '@room lunch with '
          '<a href="https://matrix.to/#/@bob:localhost">Bob</a>',
        );
        expect(message.mentionsRoom, isTrue);
        expect(message.mentionUserIds, ['@bob:localhost']);
      }
    });

    test('@room mentions the room only as a word of its own', () {
      for (final text in ['my @roommate', 'x@room', '`@room`']) {
        final message = composeMessage(
          FormattedText(text),
          mentions: const [MentionTarget.room()],
          markdown: true,
        );
        expect(message.mentionsRoom, isFalse, reason: text);
      }
      final ended = composeMessage(
        FormattedText('@room: lunch'),
        mentions: const [MentionTarget.room()],
      );
      expect(ended.mentionsRoom, isTrue);
    });

    test('@room without its target is plain text', () {
      final message = composeMessage(FormattedText('@room lunch'));
      expect(message.mentionsRoom, isFalse);
      expect(message.formattedBody, isNull);
    });

    test('the longest matching display name wins', () {
      final matches = findMentionTokens('@Ann Lee and @Ann', const [
        MentionTarget(userId: '@ann:x', displayName: 'Ann'),
        MentionTarget(userId: '@annlee:x', displayName: 'Ann Lee'),
      ]);
      expect(
        [for (final m in matches) (m.token.start, m.target.userId)],
        [(0, '@annlee:x'), (13, '@ann:x')],
      );
    });
  });

  group('emoticons', () {
    const emoticons = {'cat': 'mxc://localhost/cat'};

    test('become inline images next to mentions and formatting', () {
      final message = composeMessage(
        FormattedText('hi @Bob :cat:', [
          const FormatSpan(TextFormat.bold, 8, 13),
        ]),
        mentions: [bob],
        emoticonUrlsByShortcode: emoticons,
      );
      expect(message.body, 'hi Bob :cat:');
      expect(
        message.formattedBody,
        'hi <a href="https://matrix.to/#/@bob:localhost">Bob</a> '
        '<strong><img data-mx-emoticon src="mxc://localhost/cat" '
        'alt=":cat:" title=":cat:" height="32" /></strong>',
      );
      expect(message.mentionUserIds, ['@bob:localhost']);
    });

    test('stay literal inside code', () {
      final message = composeMessage(
        FormattedText(':cat:', [const FormatSpan(TextFormat.code, 0, 5)]),
        emoticonUrlsByShortcode: emoticons,
      );
      expect(message.formattedBody, '<code>:cat:</code>');
    });

    const cat =
        '<img data-mx-emoticon src="mxc://localhost/cat" '
        'alt=":cat:" title=":cat:" height="32" />';

    String? sent(String text, {bool markdown = true}) => composeMessage(
      FormattedText(text),
      emoticonUrlsByShortcode: emoticons,
      markdown: markdown,
    ).formattedBody;

    test('only replace the occurrences outside code, URLs and words', () {
      expect(
        sent(':cat: `:cat:` https://example.com/:cat: a:cat:'),
        '$cat <code>:cat:</code> https://example.com/:cat: a:cat:',
      );
      expect(
        sent(':cat: `:cat:` https://example.com/:cat:', markdown: false),
        '$cat `$cat` https://example.com/:cat:',
      );
    });

    test('stay literal wherever the Markdown parser makes code', () {
      expect(sent('``a ` :cat: b``'), '<code>a ` :cat: b</code>');
      expect(sent('`one\n:cat: two`'), '<code>one :cat: two</code>');
      expect(
        sent('~~~\n:cat:\n~~~\n:cat:'),
        '<pre><code>:cat:\n</code></pre>\n<p>$cat</p>',
      );
      expect(sent('```\n:cat:'), '<pre><code>:cat:\n</code></pre>');
    });

    test('stay literal in link text and destinations', () {
      expect(
        sent('[see :cat:](https://example.com) :cat:'),
        '<a href="https://example.com">see :cat:</a> $cat',
      );
      expect(
        sent('[cat](https://example.com/:cat:)'),
        '<a href="https://example.com/:cat:">cat</a>',
      );
      expect(
        sent('<https://example.com/:cat:>'),
        '<a href="https://example.com/:cat:">https://example.com/:cat:</a>',
      );
    });

    test('are replaced next to code that the parser leaves unclosed', () {
      expect(sent('`a :cat:'), '`a $cat');
    });
  });

  group('markdown', () {
    test('converts emphasis, strong, code and strikethrough', () {
      final message = composeMessage(
        FormattedText('**bold** _it_ `code` ~~gone~~'),
        markdown: true,
      );
      expect(message.body, '**bold** _it_ `code` ~~gone~~');
      expect(
        message.formattedBody,
        '<strong>bold</strong> <em>it</em> <code>code</code> <del>gone</del>',
      );
    });

    test('is ignored when the setting is off', () {
      final message = composeMessage(FormattedText('**bold**'));
      expect(message.formattedBody, isNull);
    });

    test('plain text stays plain', () {
      expect(markdownToHtml('hello there\nsecond line'), isNull);
      expect(markdownToHtml('a < b & c > d'), isNull);
      expect(markdownToHtml('~approx 5~ minutes'), isNull);
    });

    test('keeps every line break', () {
      expect(markdownToHtml('*a*\nb'), '<em>a</em><br />\nb');
    });

    test('supports links, quotes, lists and fenced code', () {
      expect(
        markdownToHtml('[site](https://x.example)'),
        '<a href="https://x.example">site</a>',
      );
      expect(
        markdownToHtml('> quoted'),
        '<blockquote>\n<p>quoted</p>\n</blockquote>',
      );
      expect(markdownToHtml('- a\n- b'), '<ul>\n<li>a</li>\n<li>b</li>\n</ul>');
      expect(
        markdownToHtml('```\nx < y\n```'),
        '<pre><code>x &lt; y\n</code></pre>',
      );
    });

    test('turns GFM tables into tables with their column alignment', () {
      expect(
        markdownToHtml(
          'Prices:\n'
          '| Item | Time | Price |\n'
          '|---|:---:|---:|\n'
          '| Tour | 1 h | **\$4** |',
        ),
        '<p>Prices:</p>\n'
        '<table>\n<thead>\n<tr>\n'
        '<th>Item</th>\n<th align="center">Time</th>\n'
        '<th align="right">Price</th>\n'
        '</tr>\n</thead>\n<tbody>\n<tr>\n'
        '<td>Tour</td>\n<td align="center">1 h</td>\n'
        '<td align="right"><strong>\$4</strong></td>\n'
        '</tr>\n</tbody>\n</table>',
      );
    });

    group('leaves text with pipes that is no table alone:', () {
      for (final (name, source) in [
        ('a shell pipeline', 'ps aux | grep meteor | wc -l'),
        ('pipelines on two lines', 'sort a.txt | uniq -c\nhead b | tail'),
        ('a single line of cells', '| left | middle | right |'),
        ('rows without a delimiter row', '| a | b |\n| c | d |'),
      ]) {
        test(name, () {
          final message = composeMessage(FormattedText(source), markdown: true);
          expect(message.body, source);
          expect(message.formattedBody, isNull);
        });
      }

      test('a table in a fenced code block', () {
        const table = '| a | b |\n|---|---|\n| 1 | 2 |';
        const source = '```\n$table\n```';
        final message = composeMessage(FormattedText(source), markdown: true);
        expect(message.body, source);
        expect(
          message.formattedBody,
          '<pre><code>| a | b |\n|---|---|\n| 1 | 2 |\n</code></pre>',
        );
      });
    });

    test('keeps rich spans and mentions inside table cells', () {
      final message = composeMessage(
        FormattedText('| Who | Note |\n|---|---|\n| @Bob | hi |', [
          const FormatSpan(TextFormat.bold, 34, 36),
        ]),
        mentions: [bob],
        markdown: true,
      );
      expect(
        message.formattedBody,
        contains(
          '<td><a href="https://matrix.to/#/@bob:localhost">Bob</a></td>\n'
          '<td><strong>hi</strong></td>',
        ),
      );
    });

    test('raw HTML is escaped instead of passed through', () {
      expect(
        markdownToHtml('**<img src=x>**'),
        '<strong>&lt;img src=x&gt;</strong>',
      );
    });

    test('images become links', () {
      expect(
        markdownToHtml('![cat](https://x.example/cat.png)'),
        '<a href="https://x.example/cat.png">cat</a>',
      );
    });

    test('rich spans are literal while the rest is Markdown', () {
      final message = composeMessage(
        FormattedText('**md** and *literal*', [
          const FormatSpan(TextFormat.underline, 11, 20),
        ]),
        markdown: true,
      );
      expect(message.formattedBody, '<strong>md</strong> and <u>*literal*</u>');
    });

    test('mentions survive Markdown processing', () {
      final message = composeMessage(
        FormattedText('**hi @Bob**'),
        mentions: [bob],
        markdown: true,
      );
      expect(message.body, '**hi Bob**');
      expect(
        message.formattedBody,
        '<strong>hi <a href="https://matrix.to/#/@bob:localhost">Bob</a>'
        '</strong>',
      );
      expect(message.mentionUserIds, ['@bob:localhost']);
    });

    test('rich quotes and code blocks keep their structure', () {
      final message = composeMessage(
        FormattedText('quoted *q*\n**after**\nx\ny', [
          const FormatSpan(TextFormat.quote, 0, 10),
          const FormatSpan(TextFormat.code, 21, 24),
        ]),
        markdown: true,
      );
      expect(
        message.formattedBody,
        '<blockquote>\n<p>quoted <em>q</em></p>\n</blockquote>\n'
        '<p><strong>after</strong></p>\n<pre><code>x\ny\n</code></pre>',
      );
    });
  });

  group('spoilers', () {
    test('rich spoilers become data-mx-spoiler spans with a safe body', () {
      final message = composeMessage(
        FormattedText('Alice lived happily ever after in the movie', [
          const FormatSpan(TextFormat.spoiler, 6, 30),
          const FormatSpan(TextFormat.bold, 12, 19),
        ]),
      );
      expect(message.body, 'Alice [Spoiler] in the movie');
      expect(
        message.formattedBody,
        'Alice <span data-mx-spoiler>lived <strong>happily</strong> '
        'ever after</span> in the movie',
      );
    });

    test('spoiler reasons go into the attribute and the fallback', () {
      final message = composeMessage(
        FormattedText('x secret y other', [
          const FormatSpan(TextFormat.spoiler, 2, 8, reason: 'a "book"'),
          const FormatSpan(TextFormat.spoiler, 11, 16),
        ]),
      );
      expect(message.body, 'x [Spoiler for a "book"] y [Spoiler]');
      expect(
        message.formattedBody,
        'x <span data-mx-spoiler="a &quot;book&quot;">secret</span> y '
        '<span data-mx-spoiler>other</span>',
      );
    });

    test('mentions inside a spoiler are hidden from the body', () {
      final message = composeMessage(
        FormattedText('ask @Bob now', [
          const FormatSpan(TextFormat.spoiler, 4, 8),
        ]),
        mentions: [bob],
      );
      expect(message.body, 'ask [Spoiler] now');
      expect(
        message.formattedBody,
        'ask <span data-mx-spoiler>'
        '<a href="https://matrix.to/#/@bob:localhost">Bob</a></span> now',
      );
    });

    test('Markdown ||spoilers|| are rendered and stripped from the body', () {
      final message = composeMessage(
        FormattedText('the **end** is ||Bob did it|| ok'),
        markdown: true,
      );
      expect(
        message.formattedBody,
        'the <strong>end</strong> is '
        '<span data-mx-spoiler="">Bob did it</span> ok',
      );
      expect(message.body, 'the **end** is [Spoiler] ok');
    });

    test('rich spoilers survive Markdown mode', () {
      final message = composeMessage(
        FormattedText('*hi* secret', [
          const FormatSpan(TextFormat.spoiler, 5, 11),
        ]),
        markdown: true,
      );
      expect(
        message.formattedBody,
        '<em>hi</em> <span data-mx-spoiler>secret</span>',
      );
      expect(message.body, '*hi* [Spoiler]');
    });

    for (final markdown in [false, true]) {
      test('a spoiler over a code block wraps the whole block '
          '(Markdown ${markdown ? 'on' : 'off'})', () {
        const text = 'intro\nsecret\nsecond\noutro';
        final message = composeMessage(
          FormattedText(text, const [
            FormatSpan(TextFormat.code, 6, 19),
            FormatSpan(TextFormat.spoiler, 0, text.length, reason: 'a "b"'),
          ]),
          markdown: markdown,
        );
        const open = '<span data-mx-spoiler="a &quot;b&quot;">';
        expect(message.body, '[Spoiler for a "b"]');
        expect(
          message.formattedBody,
          markdown
              ? '<p>${open}intro</span></p>'
                    '$open<pre><code>secret\nsecond\n</code></pre></span>\n'
                    '<p>${open}outro</span></p>'
              : '${open}intro</span>'
                    '$open<pre><code>secret\nsecond</code></pre></span>'
                    '${open}outro</span>',
        );
      });
    }

    test('a spoiler beside a code block leaves the block visible', () {
      const text = 'secret\ncode\nblock';
      final message = composeMessage(
        FormattedText(text, const [
          FormatSpan(TextFormat.spoiler, 0, 6),
          FormatSpan(TextFormat.code, 7, 17),
        ]),
      );
      expect(
        message.formattedBody,
        '<span data-mx-spoiler>secret</span>'
        '<pre><code>code\nblock</code></pre>',
      );
    });

    test('lone pipes are not spoilers', () {
      final message = composeMessage(
        FormattedText('a || b | c'),
        markdown: true,
      );
      expect(message.formattedBody, isNull);
      expect(message.body, 'a || b | c');
    });
  });
}
