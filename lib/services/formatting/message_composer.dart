/// Turns the composer's [FormattedText] into the `body` / `formatted_body`
/// pair sent to Matrix.
///
/// Precedence when Markdown is enabled: rich formatting and mentions are
/// applied first and their text is taken literally; Markdown is interpreted
/// only in the remaining, unformatted text. Rich quotes and code blocks keep
/// their block structure around the Markdown. The plain `body` keeps the
/// Markdown source, like other Matrix clients do, except for `||spoilers||`,
/// which are replaced by their fallback so the body doesn't reveal them.
/// Quotes of other messages ([FormatSpan.isLiteral]) are taken literally as
/// well, since their text was never written as Markdown.
library;

import 'package:markdown/markdown.dart' as md;
import 'package:meta/meta.dart';

import 'formatted_text.dart';
import 'html_entities.dart';
import 'message_html.dart';
import 'shortcodes.dart';

@immutable
class ComposedMessage {
  const ComposedMessage({
    required this.body,
    required this.formattedBody,
    required this.mentionUserIds,
    this.mentionsRoom = false,
  });

  final String body;

  /// Null when the message has no formatting worth sending as HTML.
  final String? formattedBody;
  final List<String> mentionUserIds;

  /// Whether the message notifies everyone in the room with `@room`.
  final bool mentionsRoom;
}

ComposedMessage composeMessage(
  FormattedText input, {
  Iterable<MentionTarget> mentions = const [],
  Map<String, String> emoticonUrlsByShortcode = const {},
  bool markdown = false,
  bool marksLiteralQuotes = false,
}) {
  final document = input.trimmed();
  final codeSpans = document.spansOf(TextFormat.code).toList();
  bool isInCode(InlineToken token) =>
      codeSpans.any((span) => span.start < token.end && span.end > token.start);
  final mentionMatches = findMentionTokens(
    document.text,
    mentions,
  ).where((match) => !isInCode(match.token)).toList();
  final mentionTokens = [for (final match in mentionMatches) match.token];
  final emoticonTokens = _emoticonTokens(
    document,
    emoticonUrlsByShortcode,
    mentionTokens: mentionTokens,
    markdown: markdown,
  );
  final tokens = [...mentionTokens, ...emoticonTokens]
    ..sort((a, b) => a.start.compareTo(b.start));

  final String? formattedBody;
  if (markdown) {
    formattedBody = _renderWithMarkdown(document, tokens);
  } else if (document.hasFormatting || tokens.isNotEmpty) {
    formattedBody = renderHtml(
      document,
      tokens,
      marksLiteralQuotes: marksLiteralQuotes,
    );
  } else {
    formattedBody = null;
  }

  var body = renderPlainText(document, tokens);
  if (markdown &&
      formattedBody != null &&
      formattedBody.contains(_spoilerTag)) {
    body = body.replaceAll(_markdownSpoilerPattern, spoilerFallback(null));
  }

  return ComposedMessage(
    body: body,
    formattedBody: formattedBody,
    mentionUserIds: {
      for (final match in mentionMatches)
        if (!match.target.isRoom) match.target.userId,
    }.toList(),
    mentionsRoom: mentionMatches.any((match) => match.target.isRoom),
  );
}

/// The `:shortcode:`s of [emoticonUrlsByShortcode] that become emoticons:
/// those whose colons open and close a shortcode, outside code, links and
/// mentions, judged by the same Markdown parsing the message is sent with.
List<InlineToken> _emoticonTokens(
  FormattedText document,
  Map<String, String> emoticonUrlsByShortcode, {
  required List<InlineToken> mentionTokens,
  required bool markdown,
}) {
  if (emoticonUrlsByShortcode.isEmpty) return const [];
  final candidates = [
    for (final token in shortcodeTokensIn(document.text))
      if (emoticonUrlsByShortcode[token.shortcode] case final url?)
        if (!richCodeOrLinkCovers(document, token.start, token.end) &&
            !mentionTokens.any(
              (mention) =>
                  mention.start < token.end && token.start < mention.end,
            ))
          emoticonToken(token.start, token.end, token.shortcode, url),
  ];
  if (!markdown || candidates.isEmpty) return candidates;
  final literal = markdownCodeOrLinkCoverage(document, [
    for (final token in candidates) (start: token.start, end: token.end),
  ], tokens: mentionTokens);
  return [
    for (final (index, token) in candidates.indexed)
      if (!literal[index]) token,
  ];
}

/// Which of [ranges] Markdown puts inside code or a link when [document] is
/// sent with each range and each of [tokens] written as an atomic piece,
/// the way mentions and emoticons are.
///
/// With [unclosedAsCode], a range after a backtick that nothing closes yet
/// counts as code too, as in a message still being typed.
List<bool> markdownCodeOrLinkCoverage(
  FormattedText document,
  List<({int start, int end})> ranges, {
  List<InlineToken> tokens = const [],
  bool unclosedAsCode = false,
}) {
  final coverage = List<bool>.filled(ranges.length, false);
  if (ranges.isEmpty || _collidesWithPlaceholders(document.text)) {
    return coverage;
  }
  final pieces = [
    ...tokens,
    for (final range in ranges)
      InlineToken(start: range.start, end: range.end, plainText: '', html: ''),
  ]..sort((a, b) => a.start.compareTo(b.start));
  final placeholderHtml = <String>[];
  final placeholderRanges = <({int start, int end})>[];
  final source = _MarkdownSourceWriter(
    document,
    pieces,
    placeholderHtml,
    placeholderRanges: placeholderRanges,
  ).write(splitBlocks(document));
  final literal = _PlaceholderContexts(
    placeholderHtml.length,
    unclosedAsCode: unclosedAsCode,
  )..visit(_parseMarkdown(source));
  for (final (index, range) in ranges.indexed) {
    coverage[index] = placeholderRanges.indexed.any(
      (placeholder) =>
          literal.inCodeOrLink.contains(placeholder.$1) &&
          placeholder.$2.start < range.end &&
          range.start < placeholder.$2.end,
    );
  }
  return coverage;
}

/// Finds the placeholders that parsed Markdown keeps inside code, links or
/// attributes such as a link destination.
class _PlaceholderContexts {
  _PlaceholderContexts(this.count, {required this.unclosedAsCode});

  final int count;
  final bool unclosedAsCode;
  final Set<int> inCodeOrLink = {};

  /// A code span never crosses a block, so an unclosed backtick only
  /// matters until the block ends.
  bool _openBacktickInBlock = false;

  static const _codeOrLinkTags = {'code', 'pre', 'a'};
  static const _blockTags = {
    'p',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'li',
    'blockquote',
    'pre',
    'ul',
    'ol',
    'hr',
    'th',
    'td',
  };

  void visit(List<md.Node> nodes, {bool insideCodeOrLink = false}) {
    for (final node in nodes) {
      switch (node) {
        case md.Text(:final text):
          _visitText(text, insideCodeOrLink: insideCodeOrLink);
        case md.Element(:final tag, :final attributes, :final children):
          if (_blockTags.contains(tag)) _openBacktickInBlock = false;
          for (final value in attributes.values) {
            _markAll(value);
          }
          visit(
            children ?? const [],
            insideCodeOrLink: insideCodeOrLink || _codeOrLinkTags.contains(tag),
          );
          if (_blockTags.contains(tag)) _openBacktickInBlock = false;
        default:
          break;
      }
    }
  }

  void _visitText(String text, {required bool insideCodeOrLink}) {
    for (var offset = 0; offset < text.length; offset++) {
      final unit = text.codeUnitAt(offset);
      if (unit == 0x60 && !insideCodeOrLink) {
        _openBacktickInBlock = true;
      }
      final index = unit - _placeholderBase;
      if (index >= 0 &&
          index < count &&
          (insideCodeOrLink || (unclosedAsCode && _openBacktickInBlock))) {
        inCodeOrLink.add(index);
      }
    }
  }

  void _markAll(String attribute) {
    for (var index = 0; index < count; index++) {
      final placeholder = String.fromCharCode(_placeholderBase + index);
      if (attribute.contains(placeholder) ||
          attribute.contains(Uri.encodeComponent(placeholder))) {
        inCodeOrLink.add(index);
      }
    }
  }
}

/// Converts Markdown [source] to Matrix HTML, or null when it contains no
/// Markdown and should go out as plain text.
String? markdownToHtml(String source) {
  final nodes = _parseMarkdown(source);
  if (_isPlainText(nodes, source)) return null;
  return _renderMarkdownNodes(nodes);
}

const String _spoilerTag = '<span data-mx-spoiler';

/// Matches what [_SpoilerSyntax] turns into a spoiler, closely enough to
/// strip it from the plain body; a `||…||` inside inline code may be replaced
/// too, which only hides more than needed.
final RegExp _markdownSpoilerPattern = RegExp(
  r'\|\|(?!\s)(?:[^|\n]|\|(?!\|))+?\|\|',
);

const int _placeholderBase = 0xE000;
const int _placeholderLimit = 0xF8FF;

bool _collidesWithPlaceholders(String text) => text.codeUnits.any(
  (unit) => unit >= _placeholderBase && unit <= _placeholderLimit,
);

String? _renderWithMarkdown(FormattedText document, List<InlineToken> tokens) {
  if (!document.hasFormatting && tokens.isEmpty) {
    return markdownToHtml(document.text);
  }
  if (_collidesWithPlaceholders(document.text)) {
    return renderHtml(document, tokens);
  }

  final placeholderHtml = <String>[];
  final writer = _MarkdownSourceWriter(document, tokens, placeholderHtml);
  final source = writer.write(splitBlocks(document));
  final nodes = _parseMarkdown(source);
  _wrapSpoileredCodeBlocks(nodes, writer.codeBlockSpoilers.iterator);
  // The renderer breaks the line before every `<pre>`; inside the spoiler
  // that line break would be hidden text of its own.
  var html = _renderMarkdownNodes(nodes).replaceAllMapped(
    _lineBreakBeforeSpoileredCode,
    (match) => '${match[1]}<pre>',
  );
  for (var i = 0; i < placeholderHtml.length; i++) {
    html = html.replaceAll(
      String.fromCharCode(_placeholderBase + i),
      placeholderHtml[i],
    );
  }
  return html;
}

/// Writes the Markdown source for a formatted document: unformatted text is
/// copied verbatim, every formatted run becomes a single placeholder
/// character whose HTML is substituted after Markdown rendering.
class _MarkdownSourceWriter {
  _MarkdownSourceWriter(
    this.document,
    this.tokens,
    this.placeholderHtml, {
    this.placeholderRanges,
  }) : _covered = List<bool>.filled(document.text.length, false) {
    for (final span in document.spans) {
      if (span.format == TextFormat.quote && !span.isLiteral) continue;
      _covered.fillRange(span.start, span.end, true);
    }
    for (final token in tokens) {
      _covered.fillRange(token.start, token.end, true);
    }
  }

  final FormattedText document;
  final List<InlineToken> tokens;
  final List<String> placeholderHtml;

  /// Where in [document] the text of each placeholder comes from.
  final List<({int start, int end})>? placeholderRanges;
  final List<bool> _covered;

  /// The spoilers of the code blocks fenced with [_spoileredCodeInfo], in
  /// order.
  final List<FormatSpan> codeBlockSpoilers = [];

  String write(List<FormattedBlock> blocks) {
    final buffer = StringBuffer();
    var separatorAfterBlock = 0;

    void ensureTrailingNewlines(int count) {
      if (buffer.isEmpty) return;
      final current = buffer.toString();
      var existing = 0;
      while (existing < count &&
          existing < current.length &&
          current.codeUnitAt(current.length - 1 - existing) == 0x0a) {
        existing++;
      }
      buffer.write('\n' * (count - existing));
    }

    for (final block in blocks) {
      switch (block) {
        case QuoteBlock(:final children):
          // A blank line keeps the following text from becoming a lazy
          // continuation of the quote.
          ensureTrailingNewlines(2);
          buffer.write(
            write(children).split('\n').map((line) => '> $line').join('\n'),
          );
          separatorAfterBlock = 2;
        case CodeBlock(:final start, :final end, :final language):
          ensureTrailingNewlines(1);
          final code = document.text.substring(start, end);
          final fence = '`' * _fenceLength(code);
          final spoiler = spoilerOverBlock(document, start, end);
          if (spoiler != null) codeBlockSpoilers.add(spoiler);
          final marker = spoiler == null ? '' : _spoileredCodeInfo;
          buffer.write('$fence$marker${language ?? ''}\n$code\n$fence');
          separatorAfterBlock = 1;
        case InlineBlock(:final start, :final end):
          ensureTrailingNewlines(separatorAfterBlock);
          separatorAfterBlock = 0;
          _writeInline(buffer, start, end);
      }
    }
    return buffer.toString();
  }

  void _writeInline(StringBuffer buffer, int start, int end) {
    final text = document.text;
    var position = start;
    while (position < end) {
      if (!_covered[position] || text.codeUnitAt(position) == 0x0a) {
        buffer.writeCharCode(text.codeUnitAt(position));
        position++;
        continue;
      }
      var runEnd = position;
      while (runEnd < end &&
          _covered[runEnd] &&
          text.codeUnitAt(runEnd) != 0x0a) {
        runEnd++;
      }
      buffer.writeCharCode(_placeholderBase + placeholderHtml.length);
      placeholderRanges?.add((start: position, end: runEnd));
      placeholderHtml.add(renderInlineHtml(document, tokens, position, runEnd));
      position = runEnd;
    }
  }

  static int _fenceLength(String code) {
    var longestRun = 0;
    var run = 0;
    for (final unit in code.codeUnits) {
      run = unit == 0x60 ? run + 1 : 0;
      if (run > longestRun) longestRun = run;
    }
    return longestRun < 3 ? 3 : longestRun + 1;
  }
}

/// Marks a fenced code block that a spoiler hides; it never collides with
/// typed text, which [_collidesWithPlaceholders] keeps free of this range.
final String _spoileredCodeInfo = String.fromCharCode(_placeholderLimit);

final String _spoileredCodeClass = 'language-$_spoileredCodeInfo';

final RegExp _lineBreakBeforeSpoileredCode = RegExp(
  r'(<span data-mx-spoiler="[^"]*">)\n<pre>',
);

/// Wraps each `<pre>` fenced with [_spoileredCodeInfo] in its spoiler, taken
/// in order from [spoilers]; see [spoilerOverBlock].
void _wrapSpoileredCodeBlocks(
  List<md.Node> nodes,
  Iterator<FormatSpan> spoilers,
) {
  for (var i = 0; i < nodes.length; i++) {
    final node = nodes[i];
    if (node is! md.Element) continue;
    final code = node.tag == 'pre' ? node.children?.firstOrNull : null;
    final language = code is md.Element ? code.attributes['class'] : null;
    if (code is md.Element &&
        language != null &&
        language.startsWith(_spoileredCodeClass) &&
        spoilers.moveNext()) {
      if (language == _spoileredCodeClass) {
        code.attributes.remove('class');
      } else {
        code.attributes['class'] =
            'language-${language.substring(_spoileredCodeClass.length)}';
      }
      final reason = spoilers.current.reason?.trim() ?? '';
      nodes[i] = md.Element('span', [node])
        ..attributes['data-mx-spoiler'] = escapeHtml(reason);
      continue;
    }
    final children = node.children;
    if (children != null) _wrapSpoileredCodeBlocks(children, spoilers);
  }
}

/// Chat-oriented Markdown: CommonMark plus GFM tables and `~~strikethrough~~`,
/// where every line break is kept. Raw HTML, indented code blocks, setext
/// headings and link reference definitions are left out because they mostly
/// trigger by accident in chat messages.
List<md.Node> _parseMarkdown(String source) {
  final document = md.Document(
    extensionSet: md.ExtensionSet.none,
    withDefaultBlockSyntaxes: false,
    blockSyntaxes: const [
      md.EmptyBlockSyntax(),
      md.HeaderSyntax(),
      md.FencedCodeBlockSyntax(),
      md.BlockquoteSyntax(),
      md.HorizontalRuleSyntax(),
      md.UnorderedListSyntax(),
      md.OrderedListSyntax(),
      md.TableSyntax(),
      md.ParagraphSyntax(),
    ],
    inlineSyntaxes: [
      _StrikethroughSyntax(),
      _SpoilerSyntax(),
      _HardLineBreakSyntax(),
    ],
  );
  final nodes = document.parseLines(
    source.replaceAll('\r\n', '\n').split('\n'),
  );
  _replaceImagesWithLinks(nodes);
  return nodes;
}

class _StrikethroughSyntax extends md.DelimiterSyntax {
  _StrikethroughSyntax()
    : super(
        '~+',
        requiresDelimiterRun: true,
        allowIntraWord: true,
        startCharacter: 0x7e,
        tags: [md.DelimiterTag('del', 2)],
      );
}

/// Discord/Element style `||spoiler||`.
class _SpoilerSyntax extends md.DelimiterSyntax {
  _SpoilerSyntax()
    : super(
        r'\|+',
        requiresDelimiterRun: true,
        allowIntraWord: true,
        startCharacter: 0x7c,
        tags: [md.DelimiterTag('span', 2)],
      );

  @override
  Iterable<md.Node>? close(
    md.InlineParser parser,
    md.Delimiter opener,
    md.Delimiter closer, {
    required String tag,
    required List<md.Node> Function() getChildren,
  }) {
    return [md.Element(tag, getChildren())..attributes['data-mx-spoiler'] = ''];
  }
}

class _HardLineBreakSyntax extends md.InlineSyntax {
  _HardLineBreakSyntax() : super(r'\n', startCharacter: 0x0a);

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.empty('br'));
    return true;
  }
}

/// Matrix images need `mxc://` sources, so `![alt](url)` is sent as a link.
void _replaceImagesWithLinks(List<md.Node> nodes) {
  for (var i = 0; i < nodes.length; i++) {
    final node = nodes[i];
    if (node is! md.Element) continue;
    if (node.tag == 'img') {
      final link = md.Element('a', [
        md.Text(escapeHtml(node.attributes['alt'] ?? '')),
      ]);
      final src = node.attributes['src'];
      if (src != null) link.attributes['href'] = src;
      nodes[i] = link;
      continue;
    }
    final children = node.children;
    if (children != null) _replaceImagesWithLinks(children);
  }
}

bool _isPlainText(List<md.Node> nodes, String source) {
  final text = StringBuffer();
  for (final node in nodes) {
    if (node is! md.Element || node.tag != 'p') return false;
    for (final child in node.children ?? const <md.Node>[]) {
      if (child is md.Text) {
        text.write(child.text);
      } else if (child is! md.Element || child.tag != 'br') {
        return false;
      }
    }
  }
  final whitespace = RegExp(r'\s');
  return decodeHtmlEntities(text.toString()).replaceAll(whitespace, '') ==
      source.replaceAll(whitespace, '');
}

String _renderMarkdownNodes(List<md.Node> nodes) {
  final html = md.HtmlRenderer().render(nodes).trim();
  final isSingleParagraph =
      nodes.length == 1 &&
      nodes.single is md.Element &&
      (nodes.single as md.Element).tag == 'p';
  if (isSingleParagraph && html.startsWith('<p>') && html.endsWith('</p>')) {
    return html.substring(3, html.length - 4);
  }
  return html;
}
