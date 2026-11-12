/// The resources message HTML may take to parse and to walk.
///
/// A few kilobytes of HTML can nest thousands of elements deep, or make the
/// parser repeat every open formatting element in every paragraph. Whatever
/// walks the tree by recursion then runs out of stack, and the tree itself
/// can take gigabytes. The budget is checked while parsing, so such HTML
/// costs no more than HTML that just fits.
///
/// The numbers are those of `native/meteor-rules/src/html_budget.rs`, which
/// the HTML of received messages has already passed. It is measured again
/// here because parsing what Rust wrote out can still yield a larger tree.
library;

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' show HtmlParser;
import 'package:meta/meta.dart';
// The parser takes its tree builder as an argument, but exports no builder.
// ignore: implementation_imports
import 'package:html/src/token.dart'
    show CharactersToken, SpaceCharactersToken, StartTagToken;
// ignore: implementation_imports
import 'package:html/src/tokenizer.dart' show HtmlTokenizer;
// ignore: implementation_imports
import 'package:html/src/treebuilder.dart' show TreeBuilder;

/// The size limit of a whole Matrix event in bytes, which is never less than
/// the length of the string.
const int maxHtmlLength = 65536;

const int maxHtmlElements = 10000;

/// How deep the HTML specification of Matrix lets elements nest.
const int maxHtmlDepth = 100;

/// The nodes of [html], or null when it is over budget.
List<dom.Node>? parseHtmlWithinBudget(String html) {
  final fragment = _parse(html, _BudgetedTreeBuilder());
  return fragment != null && _isWithinBudget(fragment) ? fragment.nodes : null;
}

/// How many elements the parser inserts for [html] before it is done or
/// stopped, which tells stopping early from refusing a finished tree.
@visibleForTesting
int elementsInsertedParsing(String html) {
  final tree = _BudgetedTreeBuilder();
  _parse(html, tree);
  return tree.inserted;
}

dom.DocumentFragment? _parse(String html, _BudgetedTreeBuilder tree) {
  if (html.length > maxHtmlLength) return null;
  try {
    return HtmlParser(html, tree: tree).parseFragment();
  } on _OverBudget {
    return null;
  }
}

/// The nodes of [html], or only its text when it is over budget.
List<dom.Node> messageHtmlNodes(String html) =>
    parseHtmlWithinBudget(html) ?? [dom.Text(_textOf(html))];

class _OverBudget implements Exception {
  const _OverBudget();
}

/// Stops the parser once it has inserted more than the budget allows, long
/// before the end of HTML that makes it insert millions of elements.
class _BudgetedTreeBuilder extends TreeBuilder {
  _BudgetedTreeBuilder() : super(true);

  int inserted = 0;

  @override
  dom.Element insertElement(StartTagToken token) {
    inserted++;
    // The root element the parser opens for a fragment is not in the message.
    if (inserted > maxHtmlElements || openElements.length > maxHtmlDepth) {
      throw const _OverBudget();
    }
    return super.insertElement(token);
  }
}

/// Measures the finished tree, which is larger than what the tree builder saw
/// when the parser cloned elements to repair misnested formatting, and deeper
/// when a `</form>` left the elements inside the form open.
bool _isWithinBudget(dom.DocumentFragment fragment) {
  var elements = 0;
  final pending = [
    for (final node in fragment.nodes)
      if (node is dom.Element) (element: node, depth: 1),
  ];
  while (pending.isNotEmpty) {
    final (:element, :depth) = pending.removeLast();
    elements++;
    if (elements > maxHtmlElements || depth > maxHtmlDepth) return false;
    for (final child in element.nodes) {
      if (child is dom.Element) pending.add((element: child, depth: depth + 1));
    }
  }
  return true;
}

String _textOf(String html) {
  final text = StringBuffer();
  final tokens = HtmlTokenizer(html);
  while (tokens.moveNext()) {
    final token = tokens.current;
    if (token is CharactersToken) text.write(token.data);
    if (token is SpaceCharactersToken) text.write(token.data);
  }
  return text.toString();
}
