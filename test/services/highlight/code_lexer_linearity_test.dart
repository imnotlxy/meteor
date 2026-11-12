import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_highlighter.dart';

/// What opens, closes, escapes or nests something in one of the languages,
/// which is what code is made of when it is meant to keep a lexer busy.
const _fragments = [
  '"',
  "'",
  '`',
  '"""',
  "'''",
  '```',
  '~~~',
  r'\',
  r'\"',
  '/*',
  '*/',
  '/',
  '//',
  '#',
  '--',
  '--[[',
  '[[',
  ']]',
  '<!--',
  '-->',
  '<![CDATA[',
  '<',
  '>',
  '</',
  '<a ',
  '<a b=',
  '<a b="',
  '<script>',
  '</script>',
  '<style>',
  '</style>',
  '<?',
  '&',
  '&a',
  '(',
  ')',
  '{',
  '}',
  '[',
  ']',
  '](',
  '[a](',
  r'$',
  r'${',
  r'$(',
  '@',
  '@@',
  ':',
  '::',
  ':a',
  'a:',
  'a: ',
  'a: |\n',
  ' - ',
  '- ',
  '> ',
  '|',
  '*',
  '**',
  '_',
  '!',
  '=',
  '==',
  ',',
  ';',
  '.',
  'a.',
  '..',
  '+',
  '-',
  '+++ ',
  '--- ',
  'r',
  'r#',
  'r#"',
  '"#',
  'b"',
  'f"',
  "'a",
  "'a'",
  "b'",
  '0',
  '0x',
  '1e',
  '1.',
  '1e+',
  'a',
  'A',
  'if',
  'a(',
  'a (',
  'class ',
  '中',
  '😀',
  ' ',
  '\t',
  '\n',
  '\r\n',
  '\n#',
  '\n# ',
  '\n[',
  '\n  ',
  '\u{0}',
];

/// Code that opens something once and then goes on without closing it.
const _openings = [
  '"',
  "'",
  '`',
  '"""',
  '/*',
  '<!--',
  '<![CDATA[',
  '<a ',
  '<a b="',
  '<script>',
  '<style>',
  '--[[',
  '[[',
  'r#"',
  'r##########"',
  '```\n',
  'a: |\n',
  '[',
  '{',
  '(',
  'a {',
  'a = [',
];

/// The most code units a lexer may read for each one of the code. The lexers
/// stay well below it on everything here, while reading the code again for
/// every token, which is what going back comes to, takes them far past it
/// at these lengths.
const _workPerCodeUnit = 8;

const _lengths = [4096, 65536];

String _repeated(String fragment, int length) =>
    (fragment * (length ~/ fragment.length + 1)).substring(0, length);

/// Backtick runs of every length up to where they fill [length], none of
/// which closes another.
String _growingBacktickRuns(int length) {
  final code = StringBuffer();
  for (var run = 1; code.length < length; run++) {
    code
      ..write('`' * run)
      ..write(' ');
  }
  return code.toString().substring(0, length);
}

void _expectLinear(CodeLanguage language, String code, String reason) {
  final scanner = language.scan(code);
  expect(
    scanner.work,
    lessThanOrEqualTo(_workPerCodeUnit * code.length + 64),
    reason: '${language.name}: $reason at ${code.length}',
  );
  final runs = scanner.runs;
  expect(runs.length % 3, 0);
  var cursor = 0;
  for (var index = 0; index < runs.length; index += 3) {
    final start = runs[index];
    final end = runs[index + 1];
    if (start < cursor ||
        end <= start ||
        end > code.length ||
        runs[index + 2] < 0 ||
        runs[index + 2] >= CodeToken.values.length) {
      fail('${language.name}: run $start..$end after $cursor for $reason');
    }
    cursor = end;
  }
}

void main() {
  for (final language in CodeLanguage.values) {
    group(language.name, () {
      test('reads repeated fragments in linear work', () {
        for (final fragment in _fragments) {
          for (final length in _lengths) {
            _expectLinear(
              language,
              _repeated(fragment, length),
              'repeated ${fragment.codeUnits}',
            );
          }
        }
      });

      test('reads what is opened and never closed in linear work', () {
        for (final opening in _openings) {
          for (final fragment in _fragments) {
            _expectLinear(
              language,
              opening + _repeated(fragment, 16384),
              'opening ${opening.codeUnits} '
              'then repeated ${fragment.codeUnits}',
            );
          }
        }
      });

      test('reads pairs of fragments in linear work', () {
        for (final first in _fragments) {
          for (final second in _fragments) {
            _expectLinear(
              language,
              _repeated(first + second, 2048),
              'repeated ${first.codeUnits} ${second.codeUnits}',
            );
          }
        }
      });

      test('reads backtick runs of growing length in linear work', () {
        for (final length in _lengths) {
          _expectLinear(language, _growingBacktickRuns(length), 'backticks');
        }
      });

      test('reads random code in linear work', () {
        final random = Random(762);
        for (var round = 0; round < 300; round++) {
          final code = StringBuffer();
          final length = 1 + random.nextInt(8192);
          // Few distinct fragments make for long runs of the same, which is
          // where repetition hurts.
          final palette = [
            for (var count = 2 + random.nextInt(6); count > 0; count--)
              _fragments[random.nextInt(_fragments.length)],
          ];
          while (code.length < length) {
            code.write(palette[random.nextInt(palette.length)]);
          }
          _expectLinear(language, code.toString(), 'random round $round');
        }
      });
    });
  }
}
