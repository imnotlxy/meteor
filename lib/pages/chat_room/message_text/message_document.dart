part of 'message_text.dart';

/// Message HTML split into blocks that need their own widgets: tables,
/// `<details>` and, once a message has any of those or nested quotes,
/// `<blockquote>`. Everything else stays in text blocks drawn as one
/// paragraph each.
class _MessageDocument {
  static const double blockSpacing = 8;

  final List<_MessageDocumentBlock> blocks;

  const _MessageDocument(this.blocks);

  /// Whether the message needs more than a single paragraph.
  bool get hasBlocks => blocks.any((block) => block.markup == null);

  /// The markup of a message drawn as a single paragraph, or null when it
  /// [hasBlocks].
  _MessageMarkup? get markup => hasBlocks ? null : blocks.single.markup;

  /// The text the height estimate measures: a collapsed `<details>` shows
  /// only its summary, and tables are estimated by
  /// [additionalEstimatedHeight] instead.
  String get estimatedText => [
    for (final block in blocks)
      if (block.markup case final markup?)
        markup.text
      else if (block.quote case final quote?)
        quote.estimatedText
      else if (block.details case final details?)
        details.summaryMarkup?.text ?? '',
  ].join('\n\n');

  Iterable<_CodeBlockHighlight> get _codeBlockHighlights sync* {
    for (final block in blocks) {
      final markups = [
        ?block.markup,
        ?block.details?.summaryMarkup,
        for (final row in block.table?.rows ?? const <_MessageTableRow>[])
          for (final cell in row.cells) cell.markup,
      ];
      for (final markup in markups) {
        for (final range in markup.codeBlockRanges) {
          if (range.highlight case final highlight?) {
            yield highlight;
          }
        }
      }
      for (final nested in [?block.quote, ?block.details?.body]) {
        yield* nested._codeBlockHighlights;
      }
    }
  }

  double get additionalEstimatedHeight {
    if (!hasBlocks) {
      return 0;
    }
    // The blank line between blocks is in [estimatedText].
    var height = 0.0;
    for (final block in blocks) {
      if (block.quote case final quote?) {
        height += quote.additionalEstimatedHeight;
      }
      final table = block.table;
      if (table == null) {
        continue;
      }
      var tableHeight = 0.0;
      for (final row in table.rows) {
        var estimatedLines = 1;
        for (final cell in row.cells) {
          estimatedLines = math.max(
            estimatedLines,
            (cell.markup.text.runes.length / 18).ceil(),
          );
        }
        tableHeight += 16 + estimatedLines * 20;
      }
      height += tableHeight;
    }
    return height;
  }
}

class _MessageDocumentBlock {
  final _MessageMarkup? markup;
  final _MessageTableData? table;
  final _MessageDocument? quote;
  final _MessageDetailsData? details;

  const _MessageDocumentBlock.text(this.markup)
    : table = null,
      quote = null,
      details = null;

  const _MessageDocumentBlock.table(this.table)
    : markup = null,
      quote = null,
      details = null;

  const _MessageDocumentBlock.quote(this.quote)
    : markup = null,
      table = null,
      details = null;

  const _MessageDocumentBlock.details(this.details)
    : markup = null,
      table = null,
      quote = null;
}

/// A `<details>` element; [summaryMarkup] is null when it has no non-empty
/// `<summary>`.
class _MessageDetailsData {
  /// Tells this `<details>` apart from the others in its message by its
  /// content, so that an edit that changes or inserts a `<details>` doesn't
  /// open the new one where an expanded one was.
  final String identity;
  final _MessageMarkup? summaryMarkup;
  final _MessageDocument body;

  const _MessageDetailsData({
    required this.identity,
    required this.summaryMarkup,
    required this.body,
  });
}

class _MessageTableData {
  final List<_MessageTableRow> rows;
  final int columnCount;

  const _MessageTableData({required this.rows, required this.columnCount});
}

class _MessageTableRow {
  final List<_MessageTableCell> cells;

  const _MessageTableRow(this.cells);
}

class _MessageTableCell {
  final _MessageMarkup markup;
  final bool isHeader;

  /// The column alignment of a Markdown table, which travels in `align`.
  final TextAlign textAlign;

  const _MessageTableCell({
    required this.markup,
    required this.isHeader,
    this.textAlign = TextAlign.start,
  });

  static TextAlign alignOf(dom.Element cell) =>
      switch (cell.attributes['align']?.trim().toLowerCase()) {
        'left' => TextAlign.left,
        'center' => TextAlign.center,
        'right' => TextAlign.right,
        _ => TextAlign.start,
      };
}

/// The parsed documents of message HTML that the bubbles, the history
/// estimates and the code highlighting share, most recently used first.
class MessageDocumentCache {
  static const int _maxEntries = 512;
  static final MessageDocumentCache instance = MessageDocumentCache._();

  /// Holds null for HTML over the parsing budget, so that it is not parsed
  /// up to the budget again each time it is asked for.
  final LinkedHashMap<String, _MessageDocument?> _documents =
      LinkedHashMap<String, _MessageDocument?>();

  MessageDocumentCache._();

  /// Forgets the documents of the messages read so far, which hold their
  /// text, so that none of it outlives the account it was shown for.
  void clear() => _documents.clear();

  @visibleForTesting
  bool holds(String html) => _documents.containsKey(html);

  /// Whether the message [html] has tables, quotes or details, which are
  /// laid out apart from its text.
  bool hasBlocks(String html) => _obtain(html)?.hasBlocks ?? false;

  /// See [_MessageDocument.estimatedText]. Null when [html] is over the
  /// parsing budget and the plain body is shown instead.
  String? estimatedText(String html) => _obtain(html)?.estimatedText;

  /// See [_MessageDocument.additionalEstimatedHeight].
  double additionalEstimatedHeight(String html) =>
      _obtain(html)?.additionalEstimatedHeight ?? 0;

  /// Parses and highlights the code blocks of [messages] that name their
  /// language. Called where messages arrive, and never from a `build()`,
  /// this leaves nothing of that for the frame that first shows them.
  void prepare(Iterable<ChatMessage> messages) {
    for (final message in messages) {
      final html = message.formattedBody;
      if (html == null ||
          !html.contains(_MessageCodeBlockRange._languageClass)) {
        continue;
      }
      for (final highlight
          in _obtain(html)?._codeBlockHighlights ??
              const <_CodeBlockHighlight>[]) {
        highlight.read();
      }
    }
  }

  /// The document of [html], or null when it is over the parsing budget and
  /// its message shows its plain body.
  _MessageDocument? _obtain(String html) {
    if (_documents.containsKey(html)) {
      final cached = _documents.remove(html);
      _documents[html] = cached;
      return cached;
    }

    final document = _MessageDocumentBuilder().build(html);
    _documents[html] = document;
    while (_documents.length > _maxEntries) {
      _documents.remove(_documents.keys.first);
    }
    return document;
  }
}

/// Splits the DOM of message HTML into the blocks of a [_MessageDocument].
/// The formatting of the elements around a block carries into it, most
/// importantly a spoiler wrapping a quote or `<details>`.
class _MessageDocumentBuilder {
  /// How often each `<details>` content was seen so far, which tells apart
  /// identical `<details>` in one message.
  final Map<String, int> _detailsOccurrences = {};

  _MessageDocument? build(String html) {
    final nodes = parseHtmlWithinBudget(html);
    if (nodes == null) {
      return null;
    }
    final markup = (_MessageMarkupBuilder()..visitAll(nodes)).takeMarkup();
    if (_needsBlocks(nodes) || _hasTextBesideQuotes(markup)) {
      final blocks = _blocks(nodes, const _MessageMarkupStyle());
      if (blocks.any((block) => block.markup == null)) {
        return _MessageDocument(List.unmodifiable(blocks));
      }
    }
    return _MessageDocument([_MessageDocumentBlock.text(markup)]);
  }

  /// A paragraph with a quote is indented as a whole to make room for the
  /// quote bar, so the text around a quote would be indented with it.
  static bool _hasTextBesideQuotes(_MessageMarkup markup) {
    if (markup.quoteRanges.isEmpty) {
      return false;
    }
    final quotes = [...markup.quoteRanges]
      ..sort((a, b) => a.start.compareTo(b.start));
    var cursor = 0;
    for (final quote in quotes) {
      if (quote.start > cursor &&
          markup.text.substring(cursor, quote.start).trim().isNotEmpty) {
        return true;
      }
      cursor = math.max(cursor, quote.end);
    }
    return markup.text.substring(cursor).trim().isNotEmpty;
  }

  /// A single paragraph paints quote bars beside its lines but cannot indent
  /// them, so nested quotes need blocks just like tables and `<details>`.
  static bool _needsBlocks(List<dom.Node> nodes, {bool inQuote = false}) {
    for (final element in nodes.whereType<dom.Element>()) {
      final name = element.localName;
      if (_MessageMarkupBuilder.droppedElements.contains(name)) {
        continue;
      }
      if (name == 'table' ||
          name == 'details' ||
          name == 'blockquote' && inQuote ||
          _needsBlocks(
            element.nodes,
            inQuote: inQuote || name == 'blockquote',
          )) {
        return true;
      }
    }
    return false;
  }

  List<_MessageDocumentBlock> _blocks(
    List<dom.Node> nodes,
    _MessageMarkupStyle style,
  ) {
    final blocks = <_MessageDocumentBlock>[];
    late final _MessageMarkupBuilder text;
    void addText() => _addTextBlock(blocks, text.takeMarkup());
    text = _MessageMarkupBuilder(
      style: style,
      onBlock: (element, style) {
        addText();
        switch (element.localName) {
          case 'table':
            final table = _table(element, style);
            if (table == null) {
              _addTextBlock(blocks, _markup([element], style));
            } else {
              blocks.add(_MessageDocumentBlock.table(table));
            }
          case 'blockquote':
            final body = _blocks(element.nodes, style);
            if (body.isNotEmpty) {
              blocks.add(
                _MessageDocumentBlock.quote(
                  _MessageDocument(List.unmodifiable(body)),
                ),
              );
            }
          case 'details':
            blocks.add(_MessageDocumentBlock.details(_details(element, style)));
        }
      },
    );
    text.visitAll(nodes);
    addText();
    return blocks;
  }

  static void _addTextBlock(
    List<_MessageDocumentBlock> blocks,
    _MessageMarkup markup,
  ) {
    if (markup.text.trim().isNotEmpty || markup.horizontalRules.isNotEmpty) {
      blocks.add(_MessageDocumentBlock.text(markup));
    }
  }

  static _MessageMarkup _markup(
    List<dom.Node> nodes,
    _MessageMarkupStyle style,
  ) => (_MessageMarkupBuilder(style: style)..visitAll(nodes)).takeMarkup();

  _MessageDetailsData _details(dom.Element details, _MessageMarkupStyle style) {
    final content = details.innerHtml;
    final occurrence = _detailsOccurrences[content] ?? 0;
    _detailsOccurrences[content] = occurrence + 1;
    final summary = _summaryOf(details)?..remove();
    final summaryMarkup = summary == null
        ? null
        : _markup(summary.nodes, style);
    return _MessageDetailsData(
      identity: '${content.length}:${content.hashCode}:$occurrence',
      summaryMarkup:
          summaryMarkup != null && summaryMarkup.text.trim().isNotEmpty
          ? summaryMarkup
          : null,
      body: _MessageDocument(List.unmodifiable(_blocks(details.nodes, style))),
    );
  }

  /// The first `<summary>` in [element] outside nested `<details>`.
  static dom.Element? _summaryOf(dom.Element element) {
    for (final child in element.children) {
      final name = child.localName;
      if (name == 'summary') {
        return child;
      }
      if (name == 'details' ||
          _MessageMarkupBuilder.droppedElements.contains(name)) {
        continue;
      }
      if (_summaryOf(child) case final summary?) {
        return summary;
      }
    }
    return null;
  }

  static _MessageTableData? _table(
    dom.Element table,
    _MessageMarkupStyle style,
  ) {
    final rows = <_MessageTableRow>[];
    var columnCount = 0;
    for (final section in table.children) {
      final isHeaderRow = section.localName == 'thead';
      for (final row in section.children) {
        if (row.localName != 'tr') {
          continue;
        }
        final cells = [
          for (final cell in row.children)
            if (cell.localName case 'th' || 'td')
              _MessageTableCell(
                markup: _markup(cell.nodes, style),
                isHeader: isHeaderRow || cell.localName == 'th',
                textAlign: _MessageTableCell.alignOf(cell),
              ),
        ];
        if (cells.isNotEmpty) {
          columnCount = math.max(columnCount, cells.length);
          rows.add(_MessageTableRow(List.unmodifiable(cells)));
        }
      }
    }
    if (rows.isEmpty) {
      return null;
    }
    return _MessageTableData(
      rows: List.unmodifiable(rows),
      columnCount: columnCount,
    );
  }
}
