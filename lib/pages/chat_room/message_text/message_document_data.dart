part of 'message_text.dart';

/// Turns the document Rust read out of a message's HTML into what the
/// widgets here lay out. Only what takes Dart is decided here: which links
/// can be opened and which mention a user, the sender's colors, and which
/// code blocks are highlighted.
_MessageDocument _documentOfData(MessageDocumentData data) =>
    _MessageDocumentReader(data).document;

/// Reads the blocks of a document with the formatting its runs point at,
/// which is worked out once for all the runs that share it.
class _MessageDocumentReader {
  final MessageDocumentData _data;
  late final List<_MessageAnchor> _anchors = _readAnchors();
  late final List<_MessageStyle> _styles = List.unmodifiable(
    _data.styles.map(_styleOf),
  );

  _MessageDocumentReader(this._data);

  _MessageDocument get document => _documentOf(_data.blocks);

  _MessageDocument _documentOf(
    List<MessageBlockData> blocks,
  ) => _MessageDocument(
    List.unmodifiable([
      for (final block in blocks)
        switch (block) {
          MessageTextBlock(:final markup) => _MessageDocumentBlock.text(
            _markupOf(markup),
          ),
          MessageTableBlock(:final rows, :final columnCount) =>
            _MessageDocumentBlock.table(
              _MessageTableData(
                rows: List.unmodifiable([
                  for (final row in rows)
                    _MessageTableRow(
                      List.unmodifiable([
                        for (final cell in row)
                          _MessageTableCell(
                            markup: _markupOf(cell.markup),
                            isHeader: cell.isHeader,
                            textAlign: switch (cell.align) {
                              MessageCellAlignment.left => TextAlign.left,
                              MessageCellAlignment.center => TextAlign.center,
                              MessageCellAlignment.right => TextAlign.right,
                              null => TextAlign.start,
                            },
                          ),
                      ]),
                    ),
                ]),
                columnCount: columnCount,
              ),
            ),
          MessageQuoteBlock(:final body) => _MessageDocumentBlock.quote(
            _documentOf(body),
          ),
          MessageDetailsBlock(:final identity, :final summary, :final body) =>
            _MessageDocumentBlock.details(
              _MessageDetailsData(
                identity: identity,
                summaryMarkup: summary == null ? null : _markupOf(summary),
                body: _documentOf(body),
              ),
            ),
        },
    ]),
  );

  _MessageMarkup _markupOf(MessageMarkupData data) {
    final runs = List<_MessageMarkupRun>.unmodifiable(data.runs.map(_runOf));
    return _MessageMarkup(
      text: data.text,
      runs: runs,
      quoteRanges: [
        for (final quote in data.quotes)
          _MessageTextRange(start: quote.start, end: quote.end),
      ],
      codeBlockRanges: [
        for (final block in data.codeBlocks)
          _MessageCodeBlockRange(
            start: block.start,
            end: block.end,
            language: switch (block.language) {
              final language? => _data.strings[language],
              null => null,
            },
          ).within(data.text),
      ],
      linkRanges: [
        for (final run in runs)
          if (run.linkUrl case final url?)
            _MessageLinkRange(start: run.start, end: run.end, url: url),
      ],
      mentionRanges: [
        for (final run in runs)
          if (run.mentionUserId case final userId? when run.mention)
            _MessageMentionRange(
              start: run.start,
              end: run.end,
              userId: userId,
            ),
      ],
      inlineImages: [
        for (final image in data.images)
          _MessageInlineImage(
            offset: image.offset,
            url: image.url,
            alt: image.alt,
            isEmoticon: image.isEmoticon,
            spoilerIndex: image.spoiler,
          ),
      ],
      spoilerRanges: List.unmodifiable([
        for (final spoiler in data.spoilers)
          _MessageSpoilerRange(
            index: spoiler.index,
            start: spoiler.start,
            end: spoiler.end,
            reason: spoiler.reason,
          ),
      ]),
      horizontalRules: data.rules,
      scriptSegments: List.unmodifiable([
        for (final script in data.scripts)
          _MessageScriptSegment(
            index: script.index,
            start: script.start,
            end: script.end,
            superscript: script.superscript,
          ),
      ]),
    );
  }

  /// What each `<a>` says together with the ones around it: one inside
  /// another adds to what the outer one says. An anchor comes after the one
  /// it is in, so that one is read already.
  List<_MessageAnchor> _readAnchors() {
    final anchors = <_MessageAnchor>[];
    for (final anchor in _data.anchors) {
      final outer = switch (anchor.outer) {
        final outer? => anchors[outer],
        null => const _MessageAnchor(),
      };
      final href = switch (anchor.href) {
        final href? => _data.strings[href],
        null => null,
      };
      final userId = _mentionedUserId(href);
      anchors.add(
        userId != null
            ? _MessageAnchor(
                link: outer.link,
                linkUrl: outer.linkUrl,
                mentionUserId: userId,
              )
            : _MessageAnchor(
                link: true,
                linkUrl: href ?? outer.linkUrl,
                mentionUserId: outer.mentionUserId,
              ),
      );
    }
    return anchors;
  }

  _MessageStyle _styleOf(MessageStyleData style) {
    final anchor = switch (style.anchor) {
      final anchor? => _anchors[anchor],
      null => const _MessageAnchor(),
    };
    return _MessageStyle(
      style,
      linkUrl: anchor.link ? _messageLinkUrl(anchor.linkUrl) : null,
      mentionUserId: anchor.mentionUserId,
      color: switch (style.color) {
        final rgb? => ContentColors.opaque(rgb),
        null => null,
      },
      backgroundColor: switch (style.backgroundColor) {
        final rgb? => ContentColors.opaque(rgb),
        null => null,
      },
    );
  }

  _MessageMarkupRun _runOf(MessageRunData run) {
    final style = _styles[run.style];
    final data = style.data;
    return _MessageMarkupRun(
      start: run.start,
      end: run.end,
      bold: data.bold,
      italic: data.italic,
      underline: data.underline,
      strike: data.strike,
      code: data.code,
      link: style.linkUrl != null,
      linkUrl: style.linkUrl,
      mention: style.mentionUserId != null,
      mentionUserId: style.mentionUserId,
      quote: data.quote,
      headingLevel: data.headingLevel,
      spoilerIndex: data.spoiler,
      spoilerLabel: data.spoilerLabel,
      color: style.color,
      backgroundColor: style.backgroundColor,
      scriptIndex: data.script,
      superscript: data.superscript,
    );
  }
}

/// What the `<a>` elements around a text say together.
class _MessageAnchor {
  final bool link;
  final String? linkUrl;
  final String? mentionUserId;

  const _MessageAnchor({this.link = false, this.linkUrl, this.mentionUserId});
}

/// A formatting with what Dart makes of its links and colors.
class _MessageStyle {
  final MessageStyleData data;

  /// Null for a link that cannot be opened, which is shown as plain text.
  final String? linkUrl;
  final String? mentionUserId;
  final Color? color;
  final Color? backgroundColor;

  const _MessageStyle(
    this.data, {
    required this.linkUrl,
    required this.mentionUserId,
    required this.color,
    required this.backgroundColor,
  });
}

/// Everything the widgets read of [data], as plain lists and maps to
/// compare, without what is false, null or empty. All but the identity of a
/// `<details>`, which only has to tell it from the others of its message.
@visibleForTesting
Object describeMessageDocumentForTesting(MessageDocumentData data) =>
    _describeDocument(_documentOfData(data));

Object _describeDocument(_MessageDocument document) => [
  for (final block in document.blocks)
    if (block.markup case final markup?)
      {'text': _describeMarkup(markup)}
    else if (block.table case final table?)
      {
        'table': {
          'columnCount': table.columnCount,
          'rows': [
            for (final row in table.rows)
              [
                for (final cell in row.cells)
                  _withoutDefaults({
                    'markup': _describeMarkup(cell.markup),
                    'isHeader': cell.isHeader,
                    'textAlign': cell.textAlign == TextAlign.start
                        ? null
                        : cell.textAlign.name,
                  }),
              ],
          ],
        },
      }
    else if (block.quote case final quote?)
      {'quote': _describeDocument(quote)}
    else if (block.details case final details?)
      {
        'details': _withoutDefaults({
          'summary': switch (details.summaryMarkup) {
            final summary? => _describeMarkup(summary),
            null => null,
          },
          'body': _describeDocument(details.body),
        }),
      },
];

Map<String, Object?> _withoutDefaults(Map<String, Object?> described) => {
  for (final MapEntry(:key, :value) in described.entries)
    if (value != null && value != false && !(value is List && value.isEmpty))
      key: value,
};

Object _describeMarkup(_MessageMarkup markup) => _withoutDefaults({
  'text': markup.text,
  'runs': [
    for (final run in markup.runs)
      _withoutDefaults({
        'start': run.start,
        'end': run.end,
        'bold': run.bold,
        'italic': run.italic,
        'underline': run.underline,
        'strike': run.strike,
        'code': run.code,
        'link': run.link,
        'linkUrl': run.linkUrl,
        'mention': run.mention,
        'mentionUserId': run.mentionUserId,
        'quote': run.quote,
        'headingLevel': run.headingLevel,
        'spoilerIndex': run.spoilerIndex,
        'spoilerLabel': run.spoilerLabel,
        'color': run.color?.toARGB32(),
        'backgroundColor': run.backgroundColor?.toARGB32(),
        'scriptIndex': run.scriptIndex,
        'superscript': run.superscript,
      }),
  ],
  'quoteRanges': [
    for (final range in markup.quoteRanges) [range.start, range.end],
  ],
  'codeBlockRanges': [
    for (final range in markup.codeBlockRanges)
      _withoutDefaults({
        'start': range.start,
        'end': range.end,
        'language': range.language,
        'highlighted': range.highlight != null,
      }),
  ],
  'linkRanges': [
    for (final link in markup.linkRanges) [link.start, link.end, link.url],
  ],
  'mentionRanges': [
    for (final mention in markup.mentionRanges)
      [mention.start, mention.end, mention.userId],
  ],
  'inlineImages': [
    for (final image in markup.inlineImages)
      _withoutDefaults({
        'offset': image.offset,
        'url': image.url,
        'alt': image.alt,
        'isEmoticon': image.isEmoticon,
        'spoilerIndex': image.spoilerIndex,
      }),
  ],
  'spoilerRanges': [
    for (final spoiler in markup.spoilerRanges)
      [spoiler.index, spoiler.start, spoiler.end, spoiler.reason],
  ],
  'horizontalRules': markup.horizontalRules,
  'scriptSegments': [
    for (final script in markup.scriptSegments)
      [script.index, script.start, script.end, script.superscript],
  ],
  'isShortEmoticonOnly': markup.isShortEmoticonOnly,
});
