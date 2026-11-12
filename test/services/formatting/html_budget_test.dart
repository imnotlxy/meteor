import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' show parseFragment;
import 'package:meteor/services/formatting/html_budget.dart';

String _nested(String tag, int depth) =>
    '${'<$tag>' * depth}x${'</$tag>' * depth}';

String? _htmlOf(List<dom.Node>? nodes) => nodes == null
    ? null
    : (dom.DocumentFragment()..nodes.addAll(nodes)).outerHtml;

/// Every paragraph gets its own copy of each <b> left open, which differ in
/// their attribute as the parser keeps only three that are alike.
String _misnestedFormatting({required int paragraphs}) {
  final formats = [for (var i = 0; i < 90; i++) '<b $i>'].join();
  return '<p>$formats${'<p>x' * paragraphs}';
}

void main() {
  test('HTML within the budget parses as it always did', () {
    const html =
        '<p>one <b>two<i>three</b>four</i></p><ul><li>a<li>b</ul>'
        '<table><tr><td>cell</table><blockquote>quote</blockquote>tail';

    expect(_htmlOf(parseHtmlWithinBudget(html)), parseFragment(html).outerHtml);
  });

  test('nesting is allowed up to the budget', () {
    expect(parseHtmlWithinBudget(_nested('div', maxHtmlDepth)), isNotNull);
    expect(parseHtmlWithinBudget(_nested('div', maxHtmlDepth + 1)), isNull);
  });

  test('nesting as deep as an event can hold is refused', () {
    expect(parseHtmlWithinBudget('<blockquote>' * 5000), isNull);
  });

  test('elements are allowed up to the budget', () {
    expect(parseHtmlWithinBudget('<br>' * maxHtmlElements), isNotNull);
    expect(parseHtmlWithinBudget('<br>' * (maxHtmlElements + 1)), isNull);
  });

  test('elements the parser adds for misnested formatting count', () {
    expect(
      parseHtmlWithinBudget(_misnestedFormatting(paragraphs: 100)),
      isNotNull,
    );
    expect(
      parseHtmlWithinBudget(_misnestedFormatting(paragraphs: 2000)),
      isNull,
    );
  });

  test('elements the parser clones while closing misnested formatting '
      'count', () {
    // Each </b> leaves a second <b> inside the paragraph.
    const repaired = '<b><p></b></p>';

    expect(parseHtmlWithinBudget(repaired * (maxHtmlElements ~/ 3)), isNotNull);
    final tooMany = repaired * (maxHtmlElements * 2 ~/ 5);
    expect(elementsInsertedParsing(tooMany), lessThan(maxHtmlElements));
    expect(parseHtmlWithinBudget(tooMany), isNull);
  });

  test('elements a closed form leaves open count as nested in it', () {
    const stillOpen = '<form><div></form>';

    expect(parseHtmlWithinBudget(stillOpen * (maxHtmlDepth ~/ 2)), isNotNull);
    expect(parseHtmlWithinBudget(stillOpen * (maxHtmlDepth ~/ 2 + 1)), isNull);
  });

  test('parsing stops when the budget is spent', () {
    // Parsed to its end, this is more than a million elements.
    final wide = _misnestedFormatting(paragraphs: 15000);
    expect(isLongerInUtf8Than(wide, maxHtmlBytes), isFalse);
    expect(elementsInsertedParsing(wide), maxHtmlElements + 1);

    expect(elementsInsertedParsing('<div>' * 5000), maxHtmlDepth + 1);
  });

  test('HTML longer than an event is refused', () {
    expect(parseHtmlWithinBudget('x' * maxHtmlBytes), isNotNull);
    expect(parseHtmlWithinBudget('x' * (maxHtmlBytes + 1)), isNull);
  });

  group('The length of HTML is counted in UTF-8 bytes', () {
    test('three for a Chinese character', () {
      final characters = '汉' * (maxHtmlBytes ~/ 3);
      expect(utf8.encode('${characters}a'), hasLength(maxHtmlBytes));

      expect(parseHtmlWithinBudget('${characters}a'), isNotNull);
      expect(parseHtmlWithinBudget('${characters}ab'), isNull);
      expect(parseHtmlWithinBudget('a$characters汉'), isNull);
    });

    test('two for an accented letter', () {
      final letters = 'é' * (maxHtmlBytes ~/ 2);
      expect(utf8.encode(letters), hasLength(maxHtmlBytes));

      expect(parseHtmlWithinBudget(letters), isNotNull);
      expect(parseHtmlWithinBudget('${letters}a'), isNull);
    });

    test('four for an emoji, which is two code units', () {
      final emoji = '😀' * (maxHtmlBytes ~/ 4);
      expect(utf8.encode(emoji), hasLength(maxHtmlBytes));

      expect(parseHtmlWithinBudget(emoji), isNotNull);
      expect(parseHtmlWithinBudget('${emoji}a'), isNull);
      expect(parseHtmlWithinBudget('a$emoji'), isNull);
    });

    test('three for half an emoji, which is encoded as a replacement', () {
      const half = '\uD83D';
      expect(utf8.encode(half), hasLength(3));

      expect(isLongerInUtf8Than(half * 2, 6), isFalse);
      expect(isLongerInUtf8Than(half * 2, 5), isTrue);
      expect(isLongerInUtf8Than('\uDE00\uD83D', 5), isTrue);
    });

    test('like encoding it would', () {
      const samples = [
        '',
        'a',
        'é',
        '汉',
        '😀',
        'aé汉😀',
        '😀汉éa',
        '汉字 and 😀😀',
      ];
      for (final sample in samples) {
        final bytes = utf8.encode(sample).length;
        for (final repeats in [1, 2, 7]) {
          final text = sample * repeats;
          expect(isLongerInUtf8Than(text, bytes * repeats), isFalse);
          if (bytes > 0) {
            expect(isLongerInUtf8Than(text, bytes * repeats - 1), isTrue);
          }
        }
      }
    });
  });
}
