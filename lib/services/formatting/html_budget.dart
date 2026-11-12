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
import 'package:html/src/token.dart' show StartTagToken;
// ignore: implementation_imports
import 'package:html/src/treebuilder.dart' show TreeBuilder;

/// The size limit of a whole Matrix event, in the UTF-8 bytes Rust counts.
const int maxHtmlBytes = 65536;

const int maxHtmlElements = 10000;

/// How deep the HTML specification of Matrix lets elements nest.
const int maxHtmlDepth = 100;

/// The nodes of [html], or null when it is over budget. Nothing may be shown
/// of such HTML, as whatever reads only its text shows what its spoilers
/// hide; its message has a plain body to show instead.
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
  if (isLongerInUtf8Than(html, maxHtmlBytes)) return null;
  try {
    return HtmlParser(html, tree: tree).parseFragment();
  } on _OverBudget {
    return null;
  }
}

/// Whether [text] takes more than [limit] bytes as UTF-8, which is counted
/// no further than it takes to tell.
@visibleForTesting
bool isLongerInUtf8Than(String text, int limit) {
  // A code unit is one to three bytes; the two of a pair are four together.
  if (text.length > limit) return true;
  if (text.length * 3 <= limit) return false;
  var bytes = 0;
  for (var index = 0; index < text.length; index++) {
    final unit = text.codeUnitAt(index);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (_isLeadSurrogate(unit) &&
        index + 1 < text.length &&
        _isTrailSurrogate(text.codeUnitAt(index + 1))) {
      bytes += 4;
      index++;
    } else {
      bytes += 3;
    }
    if (bytes > limit) return true;
  }
  return false;
}

bool _isLeadSurrogate(int unit) => unit & 0xFC00 == 0xD800;

bool _isTrailSurrogate(int unit) => unit & 0xFC00 == 0xDC00;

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
