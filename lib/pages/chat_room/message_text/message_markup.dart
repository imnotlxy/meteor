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

/// The inline images of the message [html], like emoticons; none when it is
/// over the parsing budget.
Iterable<({String url, String alt, bool isEmoticon})> inlineImagesOf(
  String html,
) => [
  for (final image
      in _MessageMarkupBuilder.parse(html)?.inlineImages ??
          const <_MessageInlineImage>[])
    (url: image.url, alt: image.alt, isEmoticon: image.isEmoticon),
];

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

  static String? languageOf(dom.Element pre) {
    final code = pre.nodes.length == 1 ? pre.nodes.single : null;
    if (code is! dom.Element ||
        code.localName != 'code' ||
        code.nodes.any((node) => node is! dom.Text)) {
      return null;
    }
    for (final name in (code.attributes['class'] ?? '').split(_asciiSpace)) {
      if (name.startsWith(_languageClass)) {
        return name.substring(_languageClass.length);
      }
    }
    return null;
  }

  static final RegExp _asciiSpace = RegExp(r'[ \t\n\r\f]+');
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

/// Turns the DOM of message HTML into a [_MessageMarkup].
///
/// With [onBlock], tables, `<details>` and `<blockquote>` are handed to it
/// instead of becoming text, so that a [_MessageDocument] can draw them as
/// widgets of their own; [takeMarkup] then ends the text before each of them.
class _MessageMarkupBuilder {
  static const Set<String> blockElements = {'table', 'details', 'blockquote'};

  /// Elements dropped together with everything nested in them: `mx-reply`
  /// holds a reply fallback, which the reply preview already shows, and the
  /// others hold code or metadata rather than message content.
  static const Set<String> droppedElements = {
    'mx-reply',
    'template',
    'script',
    'style',
    'textarea',
    'title',
    'iframe',
    'noscript',
    'noembed',
    'noframes',
    'xmp',
  };

  static const List<String> _unorderedListMarkers = ['•', '◦', '▪'];

  static final RegExp _collapsibleWhitespace = RegExp(r'[ \t\n\r\f]+');
  static final RegExp _hexColor = RegExp(r'^#([0-9a-fA-F]{6}|[0-9a-fA-F]{3})$');
  static final RegExp _shortcode = RegExp(r'^:[^:\s]+:$');

  final void Function(dom.Element block, _MessageMarkupStyle style)? onBlock;

  _MessageMarkupStyle _style;
  final List<_MessageListContext> _lists = [];
  int _scriptCount = 0;

  /// Counts the [takeMarkup] calls, which tells whether an element started
  /// in the text taken last.
  int _segment = 0;

  final StringBuffer _buffer = StringBuffer();
  int _trailingNewlines = 0;
  final List<_MessageMarkupRun> _runs = [];
  final List<_MessageTextRange> _quoteRanges = [];
  final List<_MessageCodeBlockRange> _codeBlockRanges = [];
  final List<_MessageInlineImage> _inlineImages = [];
  final List<int> _horizontalRules = [];
  final List<String> _spoilerReasons = [];
  final Map<Object, int> _spoilerIndexes = {};

  /// The buffer length right after the empty line of the last `<hr>`, which
  /// already separates it from the next block.
  int? _horizontalRuleEnd;

  _MessageMarkupBuilder({
    _MessageMarkupStyle style = const _MessageMarkupStyle(),
    this.onBlock,
  }) : _style = style {
    _spoilerIndex(style.spoiler);
  }

  /// The markup of [html], or null when it is over the parsing budget.
  static _MessageMarkup? parse(String html) {
    final nodes = parseHtmlWithinBudget(html);
    return nodes == null
        ? null
        : (_MessageMarkupBuilder()..visitAll(nodes)).takeMarkup();
  }

  static _MessageMarkup _parseForTesting(String html) => parse(html)!;

  void visitAll(Iterable<dom.Node> nodes) {
    for (final node in nodes) {
      if (node is dom.Text) {
        _appendText(node.data);
      } else if (node is dom.Element &&
          !droppedElements.contains(node.localName)) {
        _visitElement(node);
      }
    }
  }

  void _visitElement(dom.Element element) {
    final name = element.localName!;
    if (onBlock case final onBlock? when blockElements.contains(name)) {
      onBlock(element, _style);
      return;
    }
    switch (name) {
      case 'br':
        _appendNewline();
      case 'img':
        _appendInlineImage(element);
      case 'hr':
        _appendHorizontalRule();
      case 'p' || 'div':
        _appendBlockBreak();
        _visitChildren(element, _style);
        _appendBlockBreak();
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        _appendBlockBreak();
        _visitChildren(
          element,
          _style.copyWith(
            bold: true,
            headingLevel: int.parse(name.substring(1)),
          ),
        );
        _appendBlockBreak();
      case 'blockquote':
        final range = _visitRange(element, _style.copyWith(quote: true));
        if (range != null) {
          _quoteRanges.add(range);
        }
      case 'pre':
        final range = _visitRange(
          element,
          _style.copyWith(code: true, preserveWhitespace: true),
        );
        if (range != null) {
          _codeBlockRanges.add(
            _MessageCodeBlockRange(
              start: range.start,
              end: range.end,
              language: _MessageCodeBlockRange.languageOf(element),
            ),
          );
        }
      case 'ul' || 'ol':
        _visitList(element);
      case 'li':
        _visitListItem(element);
      case 'span' when element.attributes['data-mx-spoiler'] != null:
        _visitSpoiler(element, element.attributes['data-mx-spoiler']!.trim());
      default:
        _visitChildren(element, _inlineStyle(element));
    }
  }

  void _visitChildren(dom.Element element, _MessageMarkupStyle style) {
    final outer = _style;
    _style = style;
    visitAll(element.nodes);
    _style = outer;
  }

  /// Visits a block whose text gets a quote bar or code background, and
  /// returns the range of that text unless it is empty.
  _MessageTextRange? _visitRange(
    dom.Element element,
    _MessageMarkupStyle style,
  ) {
    _appendBlockBreak();
    final segment = _segment;
    final start = _buffer.length;
    _visitChildren(element, style);
    final end = _buffer.length - _trailingNewlines;
    final rangeStart = segment == _segment ? start : 0;
    _appendBlockBreak();
    return rangeStart < end
        ? _MessageTextRange(start: rangeStart, end: end)
        : null;
  }

  void _visitList(dom.Element list) {
    if (_lists.isEmpty) {
      _appendBlockBreak();
    } else {
      _appendNewline();
    }
    final ordered = list.localName == 'ol';
    final start = ordered ? int.tryParse(list.attributes['start'] ?? '') : null;
    _lists.add(_MessageListContext(ordered: ordered, nextIndex: start ?? 1));
    _visitChildren(list, _style);
    _lists.removeLast();
    if (_lists.isEmpty) {
      _appendBlockBreak();
    }
  }

  void _visitListItem(dom.Element item) {
    _appendNewline();
    final depth = math.max(0, _lists.length - 1);
    final marker =
        _lists.lastOrNull?.takeMarker(
          _unorderedListMarkers[depth % _unorderedListMarkers.length],
        ) ??
        _unorderedListMarkers.first;
    _write('  ' * depth);
    _appendDecodedText('$marker ');
    _visitChildren(item, _style);
    _appendNewline();
  }

  void _visitSpoiler(dom.Element span, String reason) {
    if (reason.isNotEmpty) {
      // Shown in front of the masked text, as Element does.
      final outer = _style;
      _style = _style.copyWith(spoilerLabel: true);
      _appendDecodedText('($reason) ');
      _style = outer;
    }
    final spoiler = Object();
    _spoilerIndexes[spoiler] = _spoilerReasons.length;
    _spoilerReasons.add(reason);
    _visitChildren(span, _style.copyWith(spoiler: spoiler));
  }

  /// The style of the text inside [element], an inline element.
  _MessageMarkupStyle _inlineStyle(dom.Element element) {
    final style = _style;
    final attributes = element.attributes;
    switch (element.localName) {
      case 'code':
        return style.copyWith(code: true);
      case 'sup' || 'sub':
        // A script nested in another one stays part of the outer one, which
        // is rendered as a single raised or lowered piece.
        return style.scriptIndex != null
            ? style
            : style.copyWith(
                scriptIndex: _scriptCount++,
                superscript: element.localName == 'sup',
              );
      case 'b' || 'strong':
        return style.copyWith(bold: true);
      case 'i' || 'em':
        return style.copyWith(italic: true);
      case 'u' || 'ins':
        return style.copyWith(underline: true);
      case 'del' || 's' || 'strike':
        return style.copyWith(strike: true);
      case 'a':
        final href = attributes['href'];
        return switch (_mentionedUserId(href)) {
          final userId? => style.copyWith(mention: true, mentionUserId: userId),
          null => style.copyWith(link: true, linkUrl: href),
        };
      case 'font' || 'span':
        return style.copyWith(
          color:
              _color(attributes['data-mx-color']) ??
              (element.localName == 'font'
                  ? _color(attributes['color'])
                  : null),
          backgroundColor: _color(attributes['data-mx-bg-color']),
        );
      default:
        return style;
    }
  }

  /// A `#rrggbb` or `#rgb` color attribute; Matrix allows nothing else.
  static Color? _color(String? value) {
    final hex = value == null
        ? null
        : _hexColor.firstMatch(value.trim())?.group(1);
    if (hex == null) {
      return null;
    }
    final rgb = hex.length == 3
        ? hex.split('').map((digit) => '$digit$digit').join()
        : hex;
    return ContentColors.opaque(int.parse(rgb, radix: 16));
  }

  /// The index of [spoiler] in the text since the last [takeMarkup]. A
  /// spoiler that started before has no reason here, since the reason is
  /// already shown where the spoiler starts.
  int? _spoilerIndex(Object? spoiler) {
    if (spoiler == null) {
      return null;
    }
    return _spoilerIndexes.putIfAbsent(spoiler, () {
      _spoilerReasons.add('');
      return _spoilerReasons.length - 1;
    });
  }

  void _write(String text) {
    if (text.isEmpty) {
      return;
    }
    _buffer.write(text);
    var newlines = 0;
    while (newlines < text.length &&
        text.codeUnitAt(text.length - 1 - newlines) == 0x0a) {
      newlines++;
    }
    _trailingNewlines = newlines == text.length
        ? _trailingNewlines + newlines
        : newlines;
  }

  bool get _atLineStart => _buffer.isEmpty || _trailingNewlines > 0;

  void _appendText(String text) {
    _appendDecodedText(
      _style.preserveWhitespace
          ? text
          : text.replaceAll(_collapsibleWhitespace, ' '),
    );
  }

  /// Appends [decoded] text, which may need no further entity decoding.
  void _appendDecodedText(String decoded) {
    var text = decoded;
    // Whitespace at the start of a line is dropped like in a browser: the
    // source line break after a `<br />`, or between </p> and <p>, which
    // would also break the \n\n dedup in _appendBlockBreak.
    if (!_style.preserveWhitespace && text.startsWith(' ') && _atLineStart) {
      text = text.substring(1);
    }
    if (text.isEmpty) {
      return;
    }

    final start = _buffer.length;
    _write(text);
    final style = _style;
    if (style.hasFormatting) {
      _runs.add(
        _MessageMarkupRun(
          start: start,
          end: _buffer.length,
          bold: style.bold,
          italic: style.italic,
          underline: style.underline,
          strike: style.strike,
          code: style.code,
          link: style.link,
          linkUrl: style.linkUrl,
          mention: style.mention,
          mentionUserId: style.mentionUserId,
          quote: style.quote,
          headingLevel: style.headingLevel,
          spoilerIndex: _spoilerIndex(style.spoiler),
          spoilerLabel: style.spoilerLabel,
          color: style.color,
          backgroundColor: style.backgroundColor,
          scriptIndex: style.scriptIndex,
          superscript: style.superscript,
        ),
      );
    }
  }

  /// Only mxc images are rendered, since fetching other URLs would leak the
  /// reader's IP address; anything else falls back to its alt text.
  void _appendInlineImage(dom.Element image) {
    final attributes = image.attributes;
    final src = attributes['src'];
    final title = attributes['title'];
    final alt = attributes['alt'] ?? title ?? '';
    if (src == null || !src.startsWith('mxc://')) {
      _appendDecodedText(alt);
      return;
    }

    _inlineImages.add(
      _MessageInlineImage(
        offset: _buffer.length,
        url: src,
        alt: alt,
        // ruma's HTML sanitizer drops `data-mx-emoticon`, so the
        // `:shortcode:` alt or title that MSC2545 senders also write is
        // accepted as the marker.
        isEmoticon:
            attributes.containsKey('data-mx-emoticon') ||
            _shortcode.hasMatch(alt) ||
            _shortcode.hasMatch(title ?? ''),
        spoilerIndex: _spoilerIndex(_style.spoiler),
      ),
    );
    _write(_MessageInlineImage.placeholder);
  }

  /// An `<hr>` takes an empty line of its own, on which the divider is
  /// painted; an empty line that already separates two blocks is reused
  /// unless it is the line of the previous `<hr>`.
  void _appendHorizontalRule() {
    if (_trailingNewlines >= 2 && _buffer.length != _horizontalRuleEnd) {
      _horizontalRules.add(_buffer.length - 1);
    } else {
      if (!_atLineStart) {
        _write('\n');
      }
      _horizontalRules.add(_buffer.length);
      _write('\n');
    }
    _horizontalRuleEnd = _buffer.length;
  }

  void _appendNewline() {
    if (!_atLineStart) {
      _write('\n');
    }
  }

  void _appendBlockBreak() {
    if (_buffer.isEmpty ||
        _buffer.length == _horizontalRuleEnd ||
        _trailingNewlines >= 2) {
      return;
    }
    _write(_trailingNewlines == 1 ? '\n' : '\n\n');
  }

  /// The markup of the text visited since the last call.
  _MessageMarkup takeMarkup() {
    // A trailing `<hr>` keeps its empty line, the last line of the text.
    final text = _trimTrailingNewlines(
      _buffer.toString(),
      minLength: _horizontalRules.lastOrNull ?? 0,
    );
    final runs = _runs
        .where((run) => run.start < text.length)
        .map((run) {
          final linkUrl = run.link ? _messageLinkUrl(run.linkUrl) : null;
          return _MessageMarkupRun(
            start: run.start,
            end: math.min(run.end, text.length),
            bold: run.bold,
            italic: run.italic,
            underline: run.underline,
            strike: run.strike,
            code: run.code,
            link: linkUrl != null,
            linkUrl: linkUrl,
            mention: run.mention,
            mentionUserId: run.mentionUserId,
            quote: run.quote,
            headingLevel: run.headingLevel,
            spoilerIndex: run.spoilerIndex,
            spoilerLabel: run.spoilerLabel,
            color: run.color,
            backgroundColor: run.backgroundColor,
            scriptIndex: run.scriptIndex,
            superscript: run.superscript,
          );
        })
        .toList(growable: false);
    final inlineImages = _inlineImages
        .where((image) => image.offset < text.length)
        .toList(growable: false);
    final markup = _MessageMarkup(
      text: text,
      runs: runs,
      quoteRanges: _clampedRanges(_quoteRanges, text.length),
      codeBlockRanges: [
        for (final range in _codeBlockRanges)
          if (range.start < text.length) range.within(text),
      ],
      linkRanges: [
        for (final run in runs)
          if (run.linkUrl case final url?)
            _MessageLinkRange(start: run.start, end: run.end, url: url),
      ],
      mentionRanges: [
        for (final run in runs)
          if (run.mention && run.mentionUserId != null)
            _MessageMentionRange(
              start: run.start,
              end: run.end,
              userId: run.mentionUserId!,
            ),
      ],
      inlineImages: inlineImages,
      spoilerRanges: _spoilerRanges(runs, inlineImages),
      horizontalRules: List.unmodifiable(
        _horizontalRules.where((offset) => offset <= text.length),
      ),
      scriptSegments: _scriptSegments(runs),
    );

    _segment++;
    _buffer.clear();
    _trailingNewlines = 0;
    _horizontalRuleEnd = null;
    for (final list in [
      _runs,
      _quoteRanges,
      _codeBlockRanges,
      _inlineImages,
      _horizontalRules,
      _spoilerReasons,
    ]) {
      list.clear();
    }
    _spoilerIndexes.clear();
    _spoilerIndex(_style.spoiler);
    return markup;
  }

  List<_MessageSpoilerRange> _spoilerRanges(
    List<_MessageMarkupRun> runs,
    List<_MessageInlineImage> inlineImages,
  ) {
    final spoilerRanges = <_MessageSpoilerRange>[];
    for (var index = 0; index < _spoilerReasons.length; index++) {
      final extents = [
        for (final run in runs)
          if (run.spoilerIndex == index) (run.start, run.end),
        for (final image in inlineImages)
          if (image.spoilerIndex == index) (image.offset, image.offset + 1),
      ];
      if (extents.isEmpty) {
        continue;
      }
      spoilerRanges.add(
        _MessageSpoilerRange(
          index: index,
          start: extents.map((extent) => extent.$1).reduce(math.min),
          end: extents.map((extent) => extent.$2).reduce(math.max),
          reason: _spoilerReasons[index],
        ),
      );
    }
    return List.unmodifiable(spoilerRanges);
  }

  static List<_MessageScriptSegment> _scriptSegments(
    List<_MessageMarkupRun> runs,
  ) {
    final scriptSegments = <_MessageScriptSegment>[];
    for (final run in runs) {
      final scriptIndex = run.scriptIndex;
      if (scriptIndex == null) {
        continue;
      }
      final previous = scriptSegments.lastOrNull;
      if (previous != null &&
          previous.index == scriptIndex &&
          previous.end == run.start) {
        scriptSegments.last = previous.extendedTo(run.end);
      } else {
        scriptSegments.add(
          _MessageScriptSegment(
            index: scriptIndex,
            start: run.start,
            end: run.end,
            superscript: run.superscript,
          ),
        );
      }
    }
    return List.unmodifiable(scriptSegments);
  }

  static List<_MessageTextRange> _clampedRanges(
    List<_MessageTextRange> ranges,
    int length,
  ) => [
    for (final range in ranges)
      if (range.start < length)
        _MessageTextRange(start: range.start, end: math.min(range.end, length)),
  ];

  static String _trimTrailingNewlines(String text, {required int minLength}) {
    var end = text.length;
    while (end > minLength && text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    return text.substring(0, end);
  }
}

class _MessageListContext {
  final bool ordered;
  int nextIndex;

  _MessageListContext({required this.ordered, required this.nextIndex});

  String takeMarker(String unorderedMarker) {
    if (!ordered) {
      return unorderedMarker;
    }
    return '${nextIndex++}.';
  }
}

class _MessageMarkupStyle {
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
  final bool preserveWhitespace;
  final int? headingLevel;

  /// Identifies the `data-mx-spoiler` span the text is in.
  final Object? spoiler;
  final bool spoilerLabel;
  final Color? color;
  final Color? backgroundColor;
  final int? scriptIndex;
  final bool superscript;

  const _MessageMarkupStyle({
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.strike = false,
    this.code = false,
    this.link = false,
    this.linkUrl,
    this.mention = false,
    this.mentionUserId,
    this.quote = false,
    this.preserveWhitespace = false,
    this.headingLevel,
    this.spoiler,
    this.spoilerLabel = false,
    this.color,
    this.backgroundColor,
    this.scriptIndex,
    this.superscript = false,
  });

  bool get hasFormatting =>
      bold ||
      italic ||
      underline ||
      strike ||
      code ||
      link ||
      mention ||
      quote ||
      headingLevel != null ||
      spoiler != null ||
      spoilerLabel ||
      color != null ||
      backgroundColor != null ||
      scriptIndex != null;

  _MessageMarkupStyle copyWith({
    bool? bold,
    bool? italic,
    bool? underline,
    bool? strike,
    bool? code,
    bool? link,
    String? linkUrl,
    bool? mention,
    String? mentionUserId,
    bool? quote,
    bool? preserveWhitespace,
    int? headingLevel,
    Object? spoiler,
    bool? spoilerLabel,
    Color? color,
    Color? backgroundColor,
    int? scriptIndex,
    bool? superscript,
  }) {
    return _MessageMarkupStyle(
      bold: bold ?? this.bold,
      italic: italic ?? this.italic,
      underline: underline ?? this.underline,
      strike: strike ?? this.strike,
      code: code ?? this.code,
      link: link ?? this.link,
      linkUrl: linkUrl ?? this.linkUrl,
      mention: mention ?? this.mention,
      mentionUserId: mentionUserId ?? this.mentionUserId,
      quote: quote ?? this.quote,
      preserveWhitespace: preserveWhitespace ?? this.preserveWhitespace,
      headingLevel: headingLevel ?? this.headingLevel,
      spoiler: spoiler ?? this.spoiler,
      spoilerLabel: spoilerLabel ?? this.spoilerLabel,
      color: color ?? this.color,
      backgroundColor: backgroundColor ?? this.backgroundColor,
      scriptIndex: scriptIndex ?? this.scriptIndex,
      superscript: superscript ?? this.superscript,
    );
  }
}

/// The spoilers of [html] as `(text, reason)` pairs, in document order.
@visibleForTesting
List<({String text, String reason})> parseMessageSpoilersForTesting(
  String html,
) {
  final markup = _MessageMarkupBuilder._parseForTesting(html);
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
  return _MessageMarkupBuilder._parseForTesting(html).horizontalRules;
}

@visibleForTesting
String parseMessageHtmlForTesting(String html) {
  return _MessageMarkupBuilder._parseForTesting(html).text;
}

/// The links of [html] that can be opened, as `(text, url)` records.
@visibleForTesting
List<(String, String)> parseMessageHtmlLinksForTesting(String html) {
  final markup = _MessageMarkupBuilder._parseForTesting(html);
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
  return _MessageMarkupBuilder._parseForTesting(html).inlineImages
      .map((image) => (image.offset, image.url, image.alt, image.isEmoticon))
      .toList(growable: false);
}

@visibleForTesting
bool isShortEmoticonOnlyHtmlForTesting(String html) {
  return _MessageMarkupBuilder._parseForTesting(html).isShortEmoticonOnly;
}
