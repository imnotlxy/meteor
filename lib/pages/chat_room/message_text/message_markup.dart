part of 'message_text.dart';

class _MessageMarkup {
  final String text;
  final List<_MessageMarkupRun> runs;
  final List<_MessageTextRange> quoteRanges;
  final List<_MessageCodeBlockRange> codeBlockRanges;
  final List<_MessageLinkRange> linkRanges;
  final List<_MessageMentionRange> mentionRanges;
  final List<_MessageInlineImage> inlineImages;
  final List<_MessageSpoilerRange> spoilerRanges;

  /// Offsets of the empty lines on which `<hr>` dividers are painted.
  final List<int> horizontalRules;
  final List<_MessageScriptSegment> scriptSegments;

  const _MessageMarkup({
    required this.text,
    required this.runs,
    required this.quoteRanges,
    required this.codeBlockRanges,
    required this.linkRanges,
    required this.mentionRanges,
    required this.inlineImages,
    required this.spoilerRanges,
    this.horizontalRules = const [],
    this.scriptSegments = const [],
  });

  /// Whether the markup is nothing but one to three custom emoticons,
  /// optionally mixed with standard emoji, which is shown enlarged like an
  /// emoji-only message.
  bool get isShortEmoticonOnly {
    if (inlineImages.isEmpty ||
        inlineImages.length > 3 ||
        inlineImages.any((image) => !image.isEmoticon)) {
      return false;
    }
    final remainder = text
        .replaceAll(_MessageInlineImage.placeholder, '')
        .replaceAll(RegExp(r'\s+'), '');
    if (remainder.isEmpty) {
      return true;
    }
    final emojiCount = _emojiClusterCount(remainder);
    return emojiCount != null && emojiCount + inlineImages.length <= 3;
  }
}

/// An `<img>` in message HTML. Its text range holds a single
/// [placeholder] character so offsets match the [WidgetSpan] it becomes.
class _MessageInlineImage {
  static const String placeholder = '\uFFFC';

  final int offset;
  final String url;
  final String alt;
  final bool isEmoticon;
  final int? spoilerIndex;

  const _MessageInlineImage({
    required this.offset,
    required this.url,
    required this.alt,
    required this.isEmoticon,
    this.spoilerIndex,
  });
}

/// The text of a `<sup>` or `<sub>`, which is laid out as one inline
/// widget and so takes a single placeholder character in the paragraph.
class _MessageScriptSegment {
  final int index;
  final int start;
  final int end;
  final bool superscript;

  const _MessageScriptSegment({
    required this.index,
    required this.start,
    required this.end,
    required this.superscript,
  });

  _MessageScriptSegment extendedTo(int end) => _MessageScriptSegment(
    index: index,
    start: start,
    end: end,
    superscript: superscript,
  );
}

class _MessageTextRange {
  final int start;
  final int end;

  const _MessageTextRange({required this.start, required this.end});
}

/// A `<pre>` block.
class _MessageCodeBlockRange extends _MessageTextRange {
  static const String _languageClass = 'language-';

  /// What the block's `<code class="language-…">` calls its language, if
  /// the block is nothing but the text of such an element. Only these
  /// blocks are highlighted: the language of code is never guessed.
  final String? language;

  /// The tokens of the block, if its language is known and it is short
  /// enough to highlight.
  final _CodeBlockHighlight? highlight;

  const _MessageCodeBlockRange({
    required super.start,
    required super.end,
    required this.language,
    this.highlight,
  });

  /// This block as it ends up in [text], with what highlights it.
  _MessageCodeBlockRange within(String text) {
    final clampedEnd = math.min(end, text.length);
    final name = language;
    final known = name == null ? null : CodeLanguage.named(name);
    return _MessageCodeBlockRange(
      start: start,
      end: clampedEnd,
      language: name,
      highlight:
          known == null || clampedEnd - start > maximumHighlightedCodeLength
          ? null
          : _CodeBlockHighlight(known, text.substring(start, clampedEnd)),
    );
  }
}

/// The tokens of one code block, which take reading all of its code. That
/// is done where messages arrive ([MessageDocumentCache.prepare]) and never
/// by the widgets that show it: a block they find unread stays plain for
/// the frame they are built in, is read once that frame is done, and
/// [addListener] tells them of its tokens.
class _CodeBlockHighlight extends ChangeNotifier {
  _CodeBlockHighlight(this._language, String code) : _unreadCode = code;

  static final List<_CodeBlockHighlight> _awaitingFrameEnd = [];

  final CodeLanguage _language;
  String? _unreadCode;
  List<int>? _tokens;

  /// The tokens as `start, end, token` for each, counted from the start of
  /// the block and with the index of a [CodeToken]; null until the code was
  /// read.
  List<int>? get tokens => _tokens;

  bool get isPending => _unreadCode != null;

  void read() {
    final code = _unreadCode;
    if (code == null) {
      return;
    }
    _unreadCode = null;
    _tokens = _language.highlight(code);
    notifyListeners();
  }

  /// For widgets, which are built during a frame.
  void readAfterFrame() {
    if (!isPending) {
      return;
    }
    if (_awaitingFrameEnd.isEmpty) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        final awaiting = List.of(_awaitingFrameEnd);
        _awaitingFrameEnd.clear();
        for (final highlight in awaiting) {
          highlight.read();
        }
      });
    }
    _awaitingFrameEnd.add(this);
  }
}

class _MessageMarkupRun {
  final int start;
  final int end;
  final bool bold;
  final bool italic;
  final bool underline;
  final bool strike;
  final bool code;
  final bool link;
  final String? linkUrl;
  final bool mention;
  final String? mentionUserId;
  final bool quote;
  final int? headingLevel;

  /// Index of the `data-mx-spoiler` span this run belongs to.
  final int? spoilerIndex;

  /// Whether this run is the "(reason)" preface shown before a spoiler.
  final bool spoilerLabel;

  /// Colors the sender picked with `data-mx-color` and `data-mx-bg-color`.
  final Color? color;
  final Color? backgroundColor;

  /// Index of the outermost `<sup>` or `<sub>` this run belongs to.
  final int? scriptIndex;
  final bool superscript;

  const _MessageMarkupRun({
    required this.start,
    required this.end,
    required this.bold,
    required this.italic,
    this.underline = false,
    required this.strike,
    required this.code,
    required this.link,
    this.linkUrl,
    required this.mention,
    this.mentionUserId,
    required this.quote,
    required this.headingLevel,
    this.spoilerIndex,
    this.spoilerLabel = false,
    this.color,
    this.backgroundColor,
    this.scriptIndex,
    this.superscript = false,
  });
}

/// What Rust read out of [html] as the tests see it, which give HTML
/// where the app has a message with its document.
_MessageDocument _documentForTesting(String html) =>
    _documentOfData(MessageDocumentCache.instance.readerForTesting!(html)!);

/// The markup of [html], which is a single paragraph.
_MessageMarkup _markupForTesting(String html) =>
    _documentForTesting(html).markup!;

/// The spoilers of [html] as `(text, reason)` pairs, in document order.
@visibleForTesting
List<({String text, String reason})> parseMessageSpoilersForTesting(
  String html,
) {
  final markup = _markupForTesting(html);
  return [
    for (final spoiler in markup.spoilerRanges)
      (
        text: markup.text.substring(spoiler.start, spoiler.end),
        reason: spoiler.reason,
      ),
  ];
}

/// The offsets of the empty lines on which [html]'s `<hr>` dividers are
/// painted.
@visibleForTesting
List<int> parseMessageHorizontalRulesForTesting(String html) {
  return _markupForTesting(html).horizontalRules;
}

/// The text of [html], with an empty line between what is laid out apart.
@visibleForTesting
String parseMessageHtmlForTesting(String html) =>
    _documentForTesting(html)._text;

/// The links of [html] that can be opened, as `(text, url)` records.
@visibleForTesting
List<(String, String)> parseMessageHtmlLinksForTesting(String html) {
  final markup = _markupForTesting(html);
  return [
    for (final link in markup.linkRanges)
      (markup.text.substring(link.start, link.end), link.url),
  ];
}

/// The inline images of [html] as `(offset, url, alt, isEmoticon)` records.
@visibleForTesting
List<(int, String, String, bool)> parseMessageHtmlImagesForTesting(
  String html,
) {
  return _markupForTesting(html).inlineImages
      .map((image) => (image.offset, image.url, image.alt, image.isEmoticon))
      .toList(growable: false);
}

@visibleForTesting
bool isShortEmoticonOnlyHtmlForTesting(String html) {
  return _markupForTesting(html).isShortEmoticonOnly;
}
