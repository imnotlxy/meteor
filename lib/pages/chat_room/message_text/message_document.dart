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

  /// Every markup of the document, those of the blocks inside it too.
  Iterable<_MessageMarkup> get _markups sync* {
    for (final block in blocks) {
      yield* [
        ?block.markup,
        ?block.details?.summaryMarkup,
        for (final row in block.table?.rows ?? const <_MessageTableRow>[])
          for (final cell in row.cells) cell.markup,
      ];
      for (final nested in [?block.quote, ?block.details?.body]) {
        yield* nested._markups;
      }
    }
  }

  /// All of the text, with an empty line between blocks.
  String get _text => [
    for (final block in blocks)
      if (block.markup case final markup?)
        markup.text
      else if (block.quote case final quote?)
        quote._text
      else if (block.details case final details?) ...[
        ?details.summaryMarkup?.text,
        details.body._text,
      ] else if (block.table case final table?)
        for (final row in table.rows)
          for (final cell in row.cells) cell.markup.text,
  ].join('\n\n');

  Iterable<_CodeBlockHighlight> get _codeBlockHighlights => _markups
      .expand((markup) => markup.codeBlockRanges)
      .map((range) => range.highlight)
      .nonNulls;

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
}

/// The documents of message HTML that the bubbles, the history estimates
/// and the code highlighting share, most recently used first. Rust reads the
/// HTML, and a message brings its document along: nothing here reads HTML,
/// as all of this is asked for while a frame is built. HTML that comes
/// without a document is shown as the plain text of its message.
class MessageDocumentCache {
  static const int _maxEntries = 512;
  static final MessageDocumentCache instance = MessageDocumentCache._();

  /// Holds null for HTML that came without a document.
  final LinkedHashMap<String, _MessageDocument?> _documents =
      LinkedHashMap<String, _MessageDocument?>();

  MessageDocumentCache._();

  /// Reads the HTML that tests lay out without a message it came with.
  @visibleForTesting
  MessageDocumentData? Function(String html)? readerForTesting;

  /// Forgets the documents of the messages read so far, which hold their
  /// text, so that none of it outlives the account it was shown for.
  void clear() => _documents.clear();

  @visibleForTesting
  bool holds(String html) => _documents.containsKey(html);

  /// Whether the message [html] has tables, quotes or details, which are
  /// laid out apart from its text. [document] is the one [html] came with.
  bool hasBlocks(String html, {MessageDocumentData? document}) =>
      _obtain(html, document)?.hasBlocks ?? false;

  /// See [_MessageDocument.estimatedText]. Null when [html] came without a
  /// document and the plain body is shown instead.
  String? estimatedText(String html, {MessageDocumentData? document}) =>
      _obtain(html, document)?.estimatedText;

  /// See [_MessageDocument.additionalEstimatedHeight].
  double additionalEstimatedHeight(
    String html, {
    MessageDocumentData? document,
  }) => _obtain(html, document)?.additionalEstimatedHeight ?? 0;

  /// Highlights the code blocks of [messages] that name their language.
  /// Called where messages arrive, and never from a `build()`, this leaves
  /// nothing of that for the frame that first shows them.
  void prepare(Iterable<ChatMessage> messages) {
    for (final message in messages) {
      final html = message.formattedBody;
      if (html == null ||
          !html.contains(_MessageCodeBlockRange._languageClass)) {
        continue;
      }
      for (final highlight
          in _obtain(html, message.document)?._codeBlockHighlights ??
              const <_CodeBlockHighlight>[]) {
        highlight.read();
      }
    }
  }

  /// What is laid out for [html], which is read from [document], the one it
  /// came with. Null without one: its message shows its plain body.
  _MessageDocument? _obtain(String html, [MessageDocumentData? document]) {
    if (_documents.containsKey(html)) {
      final cached = _documents.remove(html);
      _documents[html] = cached;
      return cached;
    }

    final data = document ?? readerForTesting?.call(html);
    final laidOut = data == null ? null : _documentOfData(data);
    _documents[html] = laidOut;
    while (_documents.length > _maxEntries) {
      _documents.remove(_documents.keys.first);
    }
    return laidOut;
  }
}
