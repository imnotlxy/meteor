/// Turns the composer's [FormattedText] into the `body` / `formatted_body`
/// pair sent to Matrix.
///
/// Precedence when Markdown is enabled: rich formatting and mentions are
/// applied first and their text is taken literally; Markdown is interpreted
/// only in the remaining, unformatted text. Rich quotes and code blocks keep
/// their block structure around the Markdown. The plain `body` keeps the
/// Markdown source, like other Matrix clients do, except for `||spoilers||`,
/// which are replaced by their fallback so the body doesn't reveal them.
library;

import 'package:markdown/markdown.dart' as md;
import 'package:meta/meta.dart';

import 'formatted_text.dart';
import 'html_entities.dart';
import 'message_html.dart';

@immutable
class ComposedMessage {
  const ComposedMessage({
    required this.body,
    required this.formattedBody,
    required this.mentionUserIds,
  });

  final String body;

  /// Null when the message has no formatting worth sending as HTML.
  final String? formattedBody;
  final List<String> mentionUserIds;
}

ComposedMessage composeMessage(
  FormattedText input, {
  Iterable<MentionTarget> mentions = const [],
  Map<String, String> emoticonUrlsByShortcode = const {},
  bool markdown = false,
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
  final emoticonTokens =
      findEmoticonTokens(document.text, emoticonUrlsByShortcode).where(
        (token) =>
            !isInCode(token) &&
            !mentionTokens.any(
              (mention) =>
                  mention.start < token.end && mention.end > token.start,
            ),
      );
  final tokens = [...mentionTokens, ...emoticonTokens]
    ..sort((a, b) => a.start.compareTo(b.start));

  final String? formattedBody;
  if (markdown) {
    formattedBody = _renderWithMarkdown(document, tokens);
  } else if (document.hasFormatting || tokens.isNotEmpty) {
    formattedBody = renderHtml(document, tokens);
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
    mentionUserIds: {for (final match in mentionMatches) match.target.userId}
        .toList(),
  );
}

final RegExp _emoteCommand = RegExp(r'^\s*/me\s+');

/// The text after a leading `/me`, which goes out as an `m.emote`, or null
/// when [input] is no such command. A bare `/me` is sent as typed.
FormattedText? emoteCommandText(FormattedText input) {
  final command = _emoteCommand.firstMatch(input.text);
  if (command == null) return null;
  final action = input.replaceRange(0, command.end, '').trimmed();
  return action.text.isEmpty ? null : action;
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

String? _renderWithMarkdown(FormattedText document, List<InlineToken> tokens) {
  if (!document.hasFormatting && tokens.isEmpty) {
    return markdownToHtml(document.text);
  }
  final collidesWithPlaceholders = document.text.codeUnits.any(
    (unit) => unit >= _placeholderBase && unit <= _placeholderLimit,
  );
  if (collidesWithPlaceholders) return renderHtml(document, tokens);

  final placeholderHtml = <String>[];
  final source = _MarkdownSourceWriter(
    document,
    tokens,
    placeholderHtml,
  ).write(splitBlocks(document));
  var html = _renderMarkdownNodes(_parseMarkdown(source));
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
  _MarkdownSourceWriter(this.document, this.tokens, this.placeholderHtml)
    : _covered = List<bool>.filled(document.text.length, false) {
    for (final span in document.spans) {
      if (span.format == TextFormat.quote) continue;
      _covered.fillRange(span.start, span.end, true);
    }
    for (final token in tokens) {
      _covered.fillRange(token.start, token.end, true);
    }
  }

  final FormattedText document;
  final List<InlineToken> tokens;
  final List<String> placeholderHtml;
  final List<bool> _covered;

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
        case CodeBlock(:final start, :final end):
          ensureTrailingNewlines(1);
          final code = document.text.substring(start, end);
          final fence = '`' * _fenceLength(code);
          buffer.write('$fence\n$code\n$fence');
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

/// Chat-oriented Markdown: CommonMark plus `~~strikethrough~~`, where every
/// line break is kept. Raw HTML, indented code blocks, setext headings and
/// link reference definitions are left out because they mostly trigger by
/// accident in chat messages.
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
