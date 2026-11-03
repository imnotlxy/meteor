import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/formatting/slash_commands.dart';

const bob = MentionTarget(userId: '@bob:localhost', displayName: 'Bob');

ComposedMessage _send(FormattedText input, {bool markdown = false}) {
  final message = parseSlashCommand(input);
  return applySlashCommand(
    message,
    composeMessage(
      message.text,
      mentions: [bob],
      markdown: message.markdown ?? markdown,
    ),
  );
}

void main() {
  group('slashCommandQueryAt', () {
    test('a slash that starts the text, followed by letters', () {
      expect(slashCommandQueryAt('/', 1), '');
      expect(slashCommandQueryAt('/sh', 3), 'sh');
      expect(slashCommandQueryAt('/sh rest', 3), 'sh');
    });

    test('nothing mid-text, after a second slash or inside the name', () {
      expect(slashCommandQueryAt('hi /sh', 6), isNull);
      expect(slashCommandQueryAt(' /sh', 4), isNull);
      expect(slashCommandQueryAt('//sh', 4), isNull);
      expect(slashCommandQueryAt('/shrug', 3), isNull);
      expect(slashCommandQueryAt('/me waves', 9), isNull);
      expect(slashCommandQueryAt('/a:b', 4), isNull);
      expect(slashCommandQueryAt('', 0), isNull);
    });
  });

  test('suggestions are the commands starting with the query', () {
    expect(slashCommandSuggestions(''), SlashCommand.values);
    expect(slashCommandSuggestions('s'), [
      SlashCommand.shrug,
      SlashCommand.spoiler,
    ]);
    expect(slashCommandSuggestions('SP'), [SlashCommand.spoiler]);
    expect(slashCommandSuggestions('x'), isEmpty);
  });

  group('/me', () {
    test('keeps the action with its formatting and mentions', () {
      final input = FormattedText('/me  waves at @Bob **hard**', [
        const FormatSpan(TextFormat.italic, 5, 10),
      ]);
      final message = parseSlashCommand(input);
      expect(message.isEmote, isTrue);
      expect(message.text.text, 'waves at @Bob **hard**');
      expect(message.text.spans, [const FormatSpan(TextFormat.italic, 0, 5)]);

      final composed = _send(input, markdown: true);
      expect(composed.body, 'waves at Bob **hard**');
      expect(composed.formattedBody, contains('<em>waves</em>'));
      expect(composed.formattedBody, contains('<strong>hard</strong>'));
      expect(composed.mentionUserIds, ['@bob:localhost']);
    });

    test('only a leading /me followed by text is a command', () {
      for (final text in ['/me', '/me   ', '/meow', 'say /me hi']) {
        final message = parseSlashCommand(FormattedText(text));
        expect(message.isEmote, isFalse, reason: text);
        expect(message.text.text, text, reason: text);
      }
      expect(parseSlashCommand(FormattedText('/me\nwaves')).text.text, 'waves');
    });
  });

  group('/shrug', () {
    test('alone sends the shrug as plain text', () {
      final composed = _send(FormattedText('/shrug'), markdown: true);
      expect(composed.body, shrugEmoticon);
      expect(composed.formattedBody, isNull);
    });

    test('puts the shrug in front, literally even with Markdown', () {
      final plain = _send(FormattedText('/shrug  who knows'), markdown: true);
      expect(plain.body, r'¯\_(ツ)_/¯ who knows');
      expect(plain.formattedBody, isNull);

      final formatted = _send(
        FormattedText('/shrug **who** knows @Bob'),
        markdown: true,
      );
      expect(formatted.body, r'¯\_(ツ)_/¯ **who** knows Bob');
      expect(
        formatted.formattedBody,
        startsWith(r'¯\_(ツ)_/¯ <strong>who</strong> knows <a href='),
      );
      expect(formatted.mentionUserIds, ['@bob:localhost']);
    });

    test('goes on a line of its own before a block', () {
      final composed = _send(FormattedText('/shrug > quoted'), markdown: true);
      expect(composed.body, '¯\\_(ツ)_/¯\n> quoted');
      expect(
        composed.formattedBody,
        startsWith('<p>¯\\_(ツ)_/¯</p><blockquote>'),
      );
    });

    test('joins the first paragraph', () {
      final composed = _send(FormattedText('/shrug *a*\n\nb'), markdown: true);
      expect(composed.formattedBody, '<p>¯\\_(ツ)_/¯ <em>a</em></p>\n<p>b</p>');
    });
  });

  group('/spoiler', () {
    test('sends the text as a spoiler like the formatting menu does', () {
      final composed = _send(FormattedText('/spoiler the butler did it'));
      expect(composed.body, '[Spoiler]');
      expect(
        composed.formattedBody,
        '<span data-mx-spoiler>the butler did it</span>',
      );
    });

    for (final markdown in [false, true]) {
      test('hides a code block inside the spoiler '
          '(Markdown ${markdown ? 'on' : 'off'})', () {
        const code = 'secret\nsecond';
        final composed = _send(
          FormattedText('/spoiler $code', const [
            FormatSpan(TextFormat.code, 9, 9 + code.length),
          ]),
          markdown: markdown,
        );
        expect(composed.body, '[Spoiler]');
        expect(
          composed.formattedBody,
          markdown
              ? '<span data-mx-spoiler=""><pre><code>$code\n</code></pre>'
                    '</span>'
              : '<span data-mx-spoiler><pre><code>$code</code></pre></span>',
        );
      });
    }

    test('keeps a typed fence hidden with Markdown on', () {
      final composed = _send(
        FormattedText('/spoiler ```\nsecret\n```'),
        markdown: true,
      );
      expect(composed.body, '[Spoiler]');
      expect(composed.formattedBody, isNot(contains('<pre>')));
      expect(
        composed.formattedBody!.replaceAll(
          RegExp(r'<span data-mx-spoiler>[^<]*</span>|<br />|\n'),
          '',
        ),
        isEmpty,
      );
    });

    test('alone is sent as typed', () {
      final composed = _send(FormattedText('/spoiler '));
      expect(composed.body, '/spoiler');
      expect(composed.formattedBody, isNull);
    });
  });

  group('/md and /plain', () {
    test('/md formats Markdown with the setting off', () {
      final composed = _send(FormattedText('/md **bold**'));
      expect(composed.body, '**bold**');
      expect(composed.formattedBody, '<strong>bold</strong>');
    });

    test('/plain sends Markdown as text with the setting on', () {
      final composed = _send(FormattedText('/plain **bold**'), markdown: true);
      expect(composed.body, '**bold**');
      expect(composed.formattedBody, isNull);
    });

    test('/plain keeps rich formatting', () {
      final composed = _send(
        FormattedText('/plain bold *x*', [
          const FormatSpan(TextFormat.bold, 7, 11),
        ]),
        markdown: true,
      );
      expect(composed.formattedBody, '<strong>bold</strong> *x*');
    });
  });

  group('everything else', () {
    test('// sends a literal slash', () {
      final composed = _send(FormattedText('//shrug not a command'));
      expect(composed.body, '/shrug not a command');
      final message = parseSlashCommand(FormattedText('//me'));
      expect(message.command, isNull);
      expect(message.text.text, '/me');
    });

    test('an unknown command is sent as typed', () {
      for (final text in ['/foo bar', '/SHRUG', '/ hi', '/shrug_x']) {
        final message = parseSlashCommand(FormattedText(text));
        expect(message.command, isNull, reason: text);
        expect(message.markdown, isNull, reason: text);
        expect(_send(FormattedText(text)).body, text, reason: text);
      }
    });
  });
}
