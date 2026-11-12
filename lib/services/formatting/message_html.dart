/// Serializes a [FormattedText] into a Matrix `body` (plain text) and
/// `formatted_body` (`org.matrix.custom.html`).
///
/// The document is first split into blocks: quotes (whole lines), code
/// blocks (inline code that spans a line break) and inline runs. Inline runs
/// carry the inline formats plus [InlineToken]s, atomic pieces such as
/// mentions and custom emoticons that keep their own markup and are never split by formatting.
library;

import 'package:meta/meta.dart';

import 'formatted_text.dart';

/// An atomic inline element that replaces `text[start, end)` on send.
@immutable
class InlineToken {
  const InlineToken({
    required this.start,
    required this.end,
    required this.plainText,
    required this.html,
    this.isLink = false,
  });

  final int start;
  final int end;
  final String plainText;
  final String html;

  /// Whether [html] is itself an `<a>`, which must not be nested in a link.
  final bool isLink;
}

/// A room member that the composer may mention as `@displayName`, or with
/// [MentionTarget.room] everyone in the room as `@room`.
@immutable
class MentionTarget {
  const MentionTarget({required this.userId, required this.displayName})
    : isRoom = false;

  const MentionTarget.room()
    : userId = '',
      displayName = roomMentionKeyword,
      isRoom = true;

  final String userId;
  final String displayName;
  final bool isRoom;

  @override
  bool operator ==(Object other) =>
      other is MentionTarget &&
      other.userId == userId &&
      other.displayName == displayName &&
      other.isRoom == isRoom;

  @override
  int get hashCode => Object.hash(userId, displayName, isRoom);
}

/// What follows the `@` of a mention of the whole room.
const String roomMentionKeyword = 'room';

/// A mention as sent on the wire: a matrix.to pill whose plain text drops the
/// leading `@`. The spec gives `@room` no link; both bodies just say `@room`.
InlineToken mentionToken(int start, int end, MentionTarget target) {
  if (target.isRoom) {
    return InlineToken(
      start: start,
      end: end,
      plainText: '@$roomMentionKeyword',
      html: '@$roomMentionKeyword',
    );
  }
  return InlineToken(
    start: start,
    end: end,
    plainText: target.displayName,
    html:
        '<a href="https://matrix.to/#/${escapeHtml(target.userId)}">'
        '${escapeHtml(target.displayName)}</a>',
    isLink: true,
  );
}

/// Finds `@displayName` occurrences that start a word, longest name first so
/// that `@Ann Lee` wins over `@Ann`. `@room` must end a word as well, so that
/// `@roommate` notifies nobody.
List<({InlineToken token, MentionTarget target})> findMentionTokens(
  String text,
  Iterable<MentionTarget> targets,
) {
  final uniqueTargets = <String, MentionTarget>{};
  for (final target in targets.where((target) => target.isRoom)) {
    uniqueTargets[target.displayName] = target;
  }
  for (final target in targets) {
    uniqueTargets.putIfAbsent(target.displayName, () => target);
  }
  final ordered = uniqueTargets.values.toList()
    ..sort((a, b) => b.displayName.length.compareTo(a.displayName.length));

  final found = <({InlineToken token, MentionTarget target})>[];
  bool overlapsFound(int start, int end) =>
      found.any((entry) => entry.token.start < end && entry.token.end > start);
  for (final target in ordered) {
    final marker = '@${target.displayName}';
    var from = 0;
    while (true) {
      final index = text.indexOf(marker, from);
      if (index < 0) break;
      final end = index + marker.length;
      final startsWord =
          index == 0 || const {' ', '\n', '\t'}.contains(text[index - 1]);
      final endsWord =
          !target.isRoom ||
          end == text.length ||
          !_wordCharacter.hasMatch(text[end]);
      if (startsWord && endsWord && !overlapsFound(index, end)) {
        found.add((token: mentionToken(index, end, target), target: target));
      }
      from = end;
    }
  }
  found.sort((a, b) => a.token.start.compareTo(b.token.start));
  return found;
}

final RegExp _wordCharacter = RegExp(r'[\p{L}\p{N}_]', unicode: true);

/// A custom emoticon as sent on the wire: an inline `<img data-mx-emoticon>`
/// whose plain text keeps the `:shortcode:`.
InlineToken emoticonToken(int start, int end, String shortcode, String url) {
  final marker = escapeHtml(':$shortcode:');
  return InlineToken(
    start: start,
    end: end,
    plainText: ':$shortcode:',
    html:
        '<img data-mx-emoticon src="${escapeHtml(url)}" '
        'alt="$marker" title="$marker" height="32" />',
  );
}

String escapeHtml(String text) {
  return text
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

sealed class FormattedBlock {
  const FormattedBlock(this.start, this.end);

  final int start;
  final int end;
}

class QuoteBlock extends FormattedBlock {
  const QuoteBlock(
    super.start,
    super.end,
    this.children, {
    this.isLiteral = false,
  });

  final List<FormattedBlock> children;

  /// See [FormatSpan.isLiteral].
  final bool isLiteral;
}

class CodeBlock extends FormattedBlock {
  const CodeBlock(super.start, super.end, {this.language});

  /// See [FormatSpan.language].
  final String? language;
}

/// What a code block may name as its language: a single word that neither
/// Markdown nor HTML reads as anything else.
final RegExp codeLanguagePattern = RegExp(r'^[A-Za-z0-9_+#.-]+$');

class InlineBlock extends FormattedBlock {
  const InlineBlock(super.start, super.end);
}

/// Splits [document] into its quote, code and inline blocks.
List<FormattedBlock> splitBlocks(FormattedText document) {
  final blocks = <FormattedBlock>[];
  var position = 0;
  for (final quote in document.quoteBlocksByOrigin()) {
    blocks.addAll(_splitCodeBlocks(document, position, quote.start));
    blocks.add(
      QuoteBlock(
        quote.start,
        quote.end,
        _splitCodeBlocks(document, quote.start, quote.end),
        isLiteral: quote.isLiteral,
      ),
    );
    position = quote.end;
  }
  blocks.addAll(_splitCodeBlocks(document, position, document.text.length));
  return blocks;
}

List<FormattedBlock> _splitCodeBlocks(
  FormattedText document,
  int start,
  int end,
) {
  final blocks = <FormattedBlock>[];
  var position = start;
  for (final span in document.spansOf(TextFormat.code)) {
    final codeStart = span.start < position ? position : span.start;
    final codeEnd = span.end > end ? end : span.end;
    final code = codeStart < codeEnd
        ? document.text.substring(codeStart, codeEnd)
        : '';
    if (!code.contains('\n') || code.trim().isEmpty) continue;
    if (position < codeStart) blocks.add(InlineBlock(position, codeStart));
    blocks.add(CodeBlock(codeStart, codeEnd, language: span.language));
    position = codeEnd;
  }
  if (position < end) blocks.add(InlineBlock(position, end));
  return blocks;
}

/// Renders [document] as Matrix HTML, with [tokens] in place of the text they
/// cover. With [marksLiteralQuotes], quotes of other messages carry
/// [literalQuoteAttribute] so that a stored draft keeps them literal; sent
/// messages leave it out.
String renderHtml(
  FormattedText document,
  List<InlineToken> tokens, {
  bool marksLiteralQuotes = false,
}) {
  return _HtmlWriter(
    document,
    tokens,
    marksLiteralQuotes: marksLiteralQuotes,
  ).writeBlocks(splitBlocks(document));
}

/// Marks a `<blockquote>` in a stored draft as [FormatSpan.isLiteral].
const String literalQuoteAttribute = 'data-meteor-literal';

/// Renders the inline content of `[start, end)` as HTML; line breaks become
/// `<br>`.
String renderInlineHtml(
  FormattedText document,
  List<InlineToken> tokens,
  int start,
  int end,
) {
  final writer = _HtmlWriter(document, tokens);
  writer.writeInline(start, end);
  return writer.toString();
}

/// The spoiler hiding any part of the block `[start, end)`, or null.
///
/// A `<pre>` can't hold inline formatting the way recipients render it, so a
/// spoiler touching a code block hides the whole block by wrapping it:
/// `<span data-mx-spoiler><pre>…</pre></span>`. Spans inside the `<pre>`
/// would be lost to renderers that re-highlight code from its text.
FormatSpan? spoilerOverBlock(FormattedText document, int start, int end) {
  return document
      .spansOf(TextFormat.spoiler)
      .where((span) => span.start < end && span.end > start)
      .firstOrNull;
}

String spoilerOpeningTag(FormatSpan spoiler) {
  final reason = spoiler.reason?.trim() ?? '';
  return reason.isEmpty
      ? '<span data-mx-spoiler>'
      : '<span data-mx-spoiler="${escapeHtml(reason)}">';
}

/// The plain-text stand-in for a spoiler, following the spec example
/// without the optional link to the spoiler text uploaded as a file, which
/// would put the text unencrypted on the media repository.
String spoilerFallback(String? reason) {
  final trimmed = reason?.trim() ?? '';
  return trimmed.isEmpty ? '[Spoiler]' : '[Spoiler for $trimmed]';
}

/// Renders [document] as the plain-text `body`: tokens use their plain text,
/// spoilers are replaced by [spoilerFallback] so the hidden text never shows
/// up in notifications or text-only clients, and quoted lines are prefixed
/// with `> `.
String renderPlainText(FormattedText document, List<InlineToken> tokens) {
  final spoilers = document.spansOf(TextFormat.spoiler).toList();
  // A spoiler running across blocks is written once, not once per block.
  FormatSpan? spoilerJustWritten;

  String inline(int start, int end) {
    final buffer = StringBuffer();
    var position = start;
    while (position < end) {
      final spoiler = spoilers
          .where((span) => span.start <= position && span.end > position)
          .firstOrNull;
      if (spoiler != null) {
        if (!identical(spoiler, spoilerJustWritten)) {
          buffer.write(spoilerFallback(spoiler.reason));
        }
        spoilerJustWritten = spoiler;
        position = spoiler.end < end ? spoiler.end : end;
        continue;
      }
      spoilerJustWritten = null;
      final token = tokens
          .where((token) => token.start == position && token.end <= end)
          .firstOrNull;
      if (token != null) {
        buffer.write(token.plainText);
        position = token.end;
        continue;
      }
      var next = end;
      for (final span in spoilers) {
        if (span.start > position && span.start < next) next = span.start;
      }
      for (final token in tokens) {
        if (token.start > position && token.start < next) next = token.start;
      }
      buffer.write(document.text.substring(position, next));
      position = next;
    }
    return buffer.toString();
  }

  String renderBlocks(List<FormattedBlock> blocks) {
    final buffer = StringBuffer();
    for (final block in blocks) {
      switch (block) {
        case QuoteBlock(:final children):
          buffer.write(
            renderBlocks(children)
                .split('\n')
                .map((line) => '> $line')
                .join('\n'),
          );
        case CodeBlock(:final start, :final end) ||
            InlineBlock(:final start, :final end):
          buffer.write(inline(start, end));
      }
    }
    return buffer.toString();
  }

  return renderBlocks(splitBlocks(document));
}

const List<TextFormat> _inlineTagOrder = [
  TextFormat.spoiler,
  TextFormat.link,
  TextFormat.bold,
  TextFormat.italic,
  TextFormat.underline,
  TextFormat.strikethrough,
  TextFormat.code,
];

class _HtmlWriter {
  _HtmlWriter(this.document, this.tokens, {this.marksLiteralQuotes = false});

  final FormattedText document;
  final List<InlineToken> tokens;
  final bool marksLiteralQuotes;
  final StringBuffer _buffer = StringBuffer();
  final List<FormatSpan> _openTags = [];

  String get _text => document.text;

  String writeBlocks(List<FormattedBlock> blocks) {
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      switch (block) {
        case QuoteBlock(:final children, :final isLiteral):
          _buffer.write(
            isLiteral && marksLiteralQuotes
                ? '<blockquote $literalQuoteAttribute>'
                : '<blockquote>',
          );
          writeBlocks(children);
          _buffer.write('</blockquote>');
        case CodeBlock(:final start, :final end, :final language):
          final spoiler = spoilerOverBlock(document, start, end);
          if (spoiler != null) _buffer.write(spoilerOpeningTag(spoiler));
          _buffer.write(
            language == null
                ? '<pre><code>'
                : '<pre><code class="language-${escapeHtml(language)}">',
          );
          _buffer.write(escapeHtml(_text.substring(start, end)));
          _buffer.write('</code></pre>');
          if (spoiler != null) _buffer.write('</span>');
        case InlineBlock(:final start, :final end):
          // A block element already breaks the line, so the line break
          // between it and its neighbouring text would show as a blank line.
          final afterBlock = i > 0 && _text.startsWith('\n', start);
          final beforeBlock =
              i < blocks.length - 1 &&
              end > start &&
              _text.codeUnitAt(end - 1) == 0x0a;
          final inlineStart = afterBlock ? start + 1 : start;
          final inlineEnd = beforeBlock && end - 1 >= inlineStart
              ? end - 1
              : end;
          writeInline(inlineStart, inlineEnd);
      }
    }
    return _buffer.toString();
  }

  void writeInline(int start, int end) {
    var position = start;
    while (position < end) {
      final token = _tokenAt(position, end);
      if (token != null) {
        _syncTags(_activeSpans(position, excludeLinks: token.isLink));
        _buffer.write(token.html);
        position = token.end;
        continue;
      }
      if (_text.codeUnitAt(position) == 0x0a) {
        _syncTags(_activeSpans(position));
        _buffer.write('<br>');
        position++;
        continue;
      }
      final segmentEnd = _nextBoundary(position, end);
      _syncTags(_activeSpans(position));
      _buffer.write(escapeHtml(_text.substring(position, segmentEnd)));
      position = segmentEnd;
    }
    _syncTags(const []);
  }

  InlineToken? _tokenAt(int position, int end) {
    for (final token in tokens) {
      if (token.start == position && token.end <= end) return token;
    }
    return null;
  }

  int _nextBoundary(int position, int end) {
    var boundary = end;
    void consider(int candidate) {
      if (candidate > position && candidate < boundary) boundary = candidate;
    }

    for (final span in document.spans) {
      if (span.format == TextFormat.quote) continue;
      consider(span.start);
      consider(span.end);
    }
    for (final token in tokens) {
      consider(token.start);
    }
    final lineBreak = _text.indexOf('\n', position);
    if (lineBreak >= 0) consider(lineBreak);
    return boundary;
  }

  List<FormatSpan> _activeSpans(int position, {bool excludeLinks = false}) {
    return [
      for (final span in document.spans)
        if (span.format != TextFormat.quote &&
            !(excludeLinks && span.format == TextFormat.link) &&
            span.start <= position &&
            span.end > position)
          span,
    ];
  }

  /// Closes and opens tags so exactly [active] are open, keeping tags that
  /// are still active open so that nested markup stays minimal.
  void _syncTags(List<FormatSpan> active) {
    var keep = 0;
    while (keep < _openTags.length &&
        active.any((span) => span.hasSameStyle(_openTags[keep]))) {
      keep++;
    }
    while (_openTags.length > keep) {
      _buffer.write(_closingTag(_openTags.removeLast().format));
    }
    final toOpen =
        active
            .where((span) => !_openTags.any((open) => open.hasSameStyle(span)))
            .toList()
          ..sort(
            (a, b) => _inlineTagOrder
                .indexOf(a.format)
                .compareTo(_inlineTagOrder.indexOf(b.format)),
          );
    for (final span in toOpen) {
      _buffer.write(_openingTag(span));
      _openTags.add(span);
    }
  }

  String _openingTag(FormatSpan span) => switch (span.format) {
    TextFormat.bold => '<strong>',
    TextFormat.italic => '<em>',
    TextFormat.underline => '<u>',
    TextFormat.strikethrough => '<del>',
    TextFormat.code => '<code>',
    TextFormat.link => '<a href="${escapeHtml(span.url ?? '')}">',
    TextFormat.spoiler => spoilerOpeningTag(span),
    TextFormat.quote => '',
  };

  String _closingTag(TextFormat format) => switch (format) {
    TextFormat.bold => '</strong>',
    TextFormat.italic => '</em>',
    TextFormat.underline => '</u>',
    TextFormat.strikethrough => '</del>',
    TextFormat.code => '</code>',
    TextFormat.link => '</a>',
    TextFormat.spoiler => '</span>',
    TextFormat.quote => '',
  };

  @override
  String toString() => _buffer.toString();
}
