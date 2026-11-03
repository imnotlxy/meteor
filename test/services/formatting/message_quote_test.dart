import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/formatting/message_quote.dart';

void main() {
  test('a quote goes in front of what is typed, on its own lines', () {
    final quoted = quoteInFront(
      FormattedText('  picked words \n'),
      FormattedText('my answer', [FormatSpan(TextFormat.bold, 3, 9)]),
    );

    expect(quoted.text, 'picked words\nmy answer');
    expect(quoted.spans, [
      FormatSpan(TextFormat.quote, 0, 12, isLiteral: true),
      FormatSpan(TextFormat.bold, 16, 22),
    ]);
  });

  test('an empty composer gets the quote and a line to write on', () {
    final quoted = quoteInFront(FormattedText('picked'));

    expect(quoted.text, 'picked\n');
    expect(quoted.spans, [FormatSpan(TextFormat.quote, 0, 6, isLiteral: true)]);
  });

  test('blank text quotes nothing', () {
    final rest = FormattedText('typed');
    expect(quoteInFront(FormattedText('  \n'), rest), rest);
  });

  test('a private reply links its header to the quoted message', () {
    final quote = privateReplyQuote(
      header: 'Erin wrote in Lounge:',
      permalink: 'https://matrix.to/#/!r%3Alocalhost/%24e',
      content: FormattedText('see *this*', [
        FormatSpan(TextFormat.italic, 4, 10),
      ]),
    );

    expect(quote.text, 'Erin wrote in Lounge:\nsee *this*\n');
    expect(
      composeMessage(quote).formattedBody,
      '<blockquote><a href="https://matrix.to/#/!r%3Alocalhost/%24e">'
      'Erin wrote in Lounge:</a><br>see <em>*this*</em></blockquote>',
    );
  });

  group('with Markdown on', () {
    test('a quoted selection stays literal while the answer is Markdown', () {
      final quoted = quoteInFront(
        FormattedText('> not nested\n*x* and `y`\n- no list'),
        FormattedText('**yes**'),
      );

      final message = composeMessage(quoted, markdown: true);

      expect(
        message.formattedBody,
        '<blockquote>\n<p>&gt; not nested<br />\n*x* and `y`<br />\n'
        '- no list</p>\n</blockquote>\n<p><strong>yes</strong></p>',
      );
      expect(
        message.body,
        '> > not nested\n> *x* and `y`\n> - no list\n**yes**',
      );
    });

    test('a private reply quote stays literal after a draft round trip, '
        'with the answer typed below it', () {
      final quote = privateReplyQuote(
        header: 'Erin wrote in Lounge:',
        permalink: 'https://matrix.to/#/!r%3Alocalhost/%24e',
        content: FormattedText('> *x* `y`'),
      );
      final restored = composerContentOf(composerDraftOf(quote)).text;

      expect(restored.spans.where((span) => span.isLiteral), isNotEmpty);
      expect(
        composeMessage(
          restored.replaceRange(restored.text.length, 0, '_answer_'),
          markdown: true,
        ).formattedBody,
        '<blockquote>\n<p><a href="https://matrix.to/#/!r%3Alocalhost/%24e">'
        'Erin wrote in Lounge:</a><br />\n&gt; *x* `y`</p>\n</blockquote>\n'
        '<p><em>answer</em></p>',
      );
    });

    test('a quote the user formats as such still reads Markdown', () {
      final message = composeMessage(
        FormattedText('*x*', [const FormatSpan(TextFormat.quote, 0, 3)]),
        markdown: true,
      );

      expect(
        message.formattedBody,
        '<blockquote>\n<p><em>x</em></p>\n</blockquote>',
      );
    });

    test('an own quote under a quoted message stays a quote of its own', () {
      final quoted = quoteInFront(FormattedText('*x*'), FormattedText('*y*'));
      final both = quoted.toggle(TextFormat.quote, 4, 7);

      expect(
        composeMessage(both, markdown: true).formattedBody,
        '<blockquote>\n<p>*x*</p>\n</blockquote>\n'
        '<blockquote>\n<p><em>y</em></p>\n</blockquote>',
      );
      expect(composerContentOf(composerDraftOf(both)).text.spans, both.spans);
    });

    test('sent HTML does not carry the draft-only literal marker', () {
      final quoted = quoteInFront(FormattedText('*x*'), FormattedText('ok'));

      expect(
        composeMessage(quoted).formattedBody,
        '<blockquote>*x*</blockquote>ok',
      );
      expect(
        composerDraftOf(quoted).htmlText,
        '<blockquote $literalQuoteAttribute>*x*</blockquote>ok',
      );
    });
  });
}
