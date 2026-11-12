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
    expect(_htmlOf(messageHtmlNodes(html)), parseFragment(html).outerHtml);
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
    expect(wide.length, lessThan(maxHtmlLength));
    expect(elementsInsertedParsing(wide), maxHtmlElements + 1);

    expect(elementsInsertedParsing('<div>' * 5000), maxHtmlDepth + 1);
  });

  test('HTML longer than an event is refused', () {
    expect(parseHtmlWithinBudget('x' * maxHtmlLength), isNotNull);
    expect(parseHtmlWithinBudget('x' * (maxHtmlLength + 1)), isNull);
  });

  test('a message over budget keeps only its text', () {
    final nodes = messageHtmlNodes(
      'a &amp; <b>b</b>${_nested('div', maxHtmlDepth + 1)}<!-- no --> c',
    );

    expect(nodes, hasLength(1));
    expect((nodes.single as dom.Text).data, 'a & bx c');
  });
}
