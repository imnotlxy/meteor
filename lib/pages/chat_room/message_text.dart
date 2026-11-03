part of 'chat_room_page.dart';

/// Renders Matrix formatted text, including horizontally scrollable tables.
///
/// On desktop, [selectable] wraps the content in a [SelectionArea] so the user
/// can drag-select; mobile keeps the long-press "Select text" sheet instead.
class _MessageText extends StatelessWidget {
  final String text;
  final String? formattedText;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;

  /// Foreground for links; defaults to the text color, which keeps links on
  /// tinted bubbles readable while the underline still marks them.
  final Color? linkColor;
  final bool selectable;

  /// Width reserved after the last character so a caller can overlay a
  /// footer there; the paragraph wraps it to a new line when it doesn't fit.
  /// Ignored when the content contains tables.
  final double? trailingInset;

  /// Identifies the message in [_SpoilerReveals] so revealed spoilers stay
  /// revealed when the bubble is rebuilt; without it they reset with the
  /// widget.
  final String? spoilerScope;

  /// Identifies the message in [_ExpandedDetails]; without it `<details>`
  /// collapse again when the bubble is rebuilt.
  final _MessageDetailsScope? detailsScope;

  /// The message whose reply quotes what is selected in this text; see
  /// [_MessageTextSelection].
  final String? quotableMessageId;

  const _MessageText({
    required this.text,
    this.formattedText,
    required this.style,
    this.textAlign = TextAlign.start,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.selectable = false,
    this.trailingInset,
    this.spoilerScope,
    this.detailsScope,
    this.quotableMessageId,
  });

  @override
  Widget build(BuildContext context) {
    final html = formattedText;
    final document = html == null
        ? null
        : _MessageDocumentCache.instance.obtain(html);
    final content = document == null || !document.hasBlocks
        ? _MessageParagraph(
            text: text,
            formattedText: formattedText,
            style: style,
            textAlign: textAlign,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            trailingInset: trailingInset,
            spoilerScope: spoilerScope,
          )
        : _MessageDocumentView(
            document: document,
            style: style,
            textAlign: textAlign,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            spoilerScope: spoilerScope,
            detailsScope: detailsScope,
          );

    if (!selectable || !_supportsInlineMessageSelection) {
      return content;
    }

    final selectionArea = _QuotableSelectionArea(
      messageId: quotableMessageId,
      child: content,
    );
    final textColor = style.color;
    if (textColor == null) {
      return selectionArea;
    }

    return TextSelectionTheme(
      data: TextSelectionTheme.of(context)
          .copyWith(selectionColor: textColor.withValues(alpha: 0.28)),
      child: selectionArea,
    );
  }
}

/// The text selected in a message bubble on desktop, which replying from
/// that message's menu quotes. Selecting in one bubble takes the focus from
/// the others, which clears their selections, so only one is kept.
abstract final class _MessageTextSelection {
  static ({Object area, String messageId, String text})? _current;

  /// What is selected in the message with [messageId], if anything.
  static String? textIn(String messageId) {
    final current = _current;
    return current != null && current.messageId == messageId
        ? current.text
        : null;
  }

  static void _update(Object area, String messageId, String? text) {
    if (text != null && text.trim().isNotEmpty) {
      _current = (area: area, messageId: messageId, text: text);
    } else {
      _release(area);
    }
  }

  static void _release(Object area) {
    if (identical(_current?.area, area)) {
      _current = null;
    }
  }
}

/// A [SelectionArea] without a context menu of its own: the message's menu
/// opens instead, and offers to reply with a quote of the selection.
class _QuotableSelectionArea extends StatefulWidget {
  final String? messageId;
  final Widget child;

  const _QuotableSelectionArea({required this.messageId, required this.child});

  @override
  State<_QuotableSelectionArea> createState() => _QuotableSelectionAreaState();
}

class _QuotableSelectionAreaState extends State<_QuotableSelectionArea> {
  void _handleSelectionChanged(SelectedContent? content) {
    final messageId = widget.messageId;
    if (messageId == null) {
      return;
    }
    _MessageTextSelection._update(this, messageId, content?.plainText);
  }

  @override
  void didUpdateWidget(_QuotableSelectionArea oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.messageId != widget.messageId) {
      _MessageTextSelection._release(this);
    }
  }

  @override
  void dispose() {
    _MessageTextSelection._release(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SelectionArea(
      contextMenuBuilder: (_, _) => const SizedBox.shrink(),
      onSelectionChanged: _handleSelectionChanged,
      child: widget.child,
    );
  }
}

bool get _supportsInlineMessageSelection {
  return switch (defaultTargetPlatform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    TargetPlatform.android ||
    TargetPlatform.fuchsia ||
    TargetPlatform.iOS => false,
  };
}

/// A single paragraph of message text with quote bars, code block backgrounds
/// and mention pills painted behind a regular [Text.rich].
class _MessageParagraph extends StatefulWidget {
  final String text;
  final String? formattedText;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final double? trailingInset;
  final String? spoilerScope;

  const _MessageParagraph({
    required this.text,
    this.formattedText,
    required this.style,
    this.textAlign = TextAlign.start,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.trailingInset,
    this.spoilerScope,
  });

  @override
  State<_MessageParagraph> createState() => _MessageParagraphState();
}

class _MessageParagraphState extends State<_MessageParagraph> {
  final GlobalKey _paragraphKey = GlobalKey();
  final List<TapGestureRecognizer> _recognizers = [];
  final Set<int> _locallyRevealedSpoilers = {};
  late _MessageParagraphContent _content;
  late TextSpan _span;
  Set<int> _revealedSpoilers = const {};
  AppLocalizations? _l10n;
  AppFonts? _fonts;

  @override
  void initState() {
    super.initState();
    _SpoilerReveals.instance.addListener(_handleSpoilerRevealsChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Spoiler labels in the cached span are localized, and its code and
    // emoji spans name font families.
    final l10n = context.l10n;
    final fonts = AppFonts.of(context);
    if (l10n != _l10n || fonts != _fonts) {
      _l10n = l10n;
      _fonts = fonts;
      _rebuild();
    }
  }

  @override
  void didUpdateWidget(covariant _MessageParagraph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.formattedText != widget.formattedText ||
        oldWidget.style != widget.style ||
        oldWidget.onMentionTap != widget.onMentionTap ||
        oldWidget.linkColor != widget.linkColor ||
        oldWidget.trailingInset != widget.trailingInset ||
        oldWidget.spoilerScope != widget.spoilerScope) {
      _rebuild();
    }
  }

  @override
  void dispose() {
    _SpoilerReveals.instance.removeListener(_handleSpoilerRevealsChanged);
    _disposeRecognizers();
    super.dispose();
  }

  String? _spoilerKey(int index) {
    final scope = widget.spoilerScope;
    return scope == null ? null : '$scope#$index';
  }

  Set<int> _resolveRevealedSpoilers() {
    return {
      for (final spoiler in _content.spoilerRanges)
        if (_locallyRevealedSpoilers.contains(spoiler.index) ||
            _SpoilerReveals.instance.isRevealed(_spoilerKey(spoiler.index)))
          spoiler.index,
    };
  }

  void _handleSpoilerRevealsChanged() {
    if (_content.spoilerRanges.isEmpty) {
      return;
    }
    final revealed = _resolveRevealedSpoilers();
    if (setEquals(revealed, _revealedSpoilers)) {
      return;
    }
    setState(_rebuild);
  }

  void _revealSpoiler(int index) {
    _locallyRevealedSpoilers.add(index);
    final key = _spoilerKey(index);
    if (key != null) {
      _SpoilerReveals.instance.reveal(key);
    }
    if (mounted && !_revealedSpoilers.contains(index)) {
      setState(_rebuild);
    }
  }

  void _disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  void _rebuild() {
    _disposeRecognizers();
    _content = _MessageParagraphContent.resolve(
      text: widget.text,
      formattedText: widget.formattedText,
    );
    _revealedSpoilers = _resolveRevealedSpoilers();
    final fonts = _fonts!;
    _span = withEmojiFont(_buildSpan(_content, fonts), fonts.emoji) as TextSpan;
  }

  @override
  Widget build(BuildContext context) {
    final content = _content;
    final leftInset =
        (content.quoteRanges.isNotEmpty
            ? _MessageParagraphContent.quoteInset
            : 0.0) +
        (content.codeBlockRanges.isNotEmpty
            ? _MessageParagraphContent.codeBlockInset
            : 0.0);
    final rightInset = content.codeBlockRanges.isNotEmpty
        ? _MessageParagraphContent.codeBlockInset
        : 0.0;
    final verticalInset = content.codeBlockRanges.isNotEmpty
        ? _MessageParagraphContent.codeBlockVerticalInset
        : 0.0;
    final text = Text.rich(
      _span,
      key: _paragraphKey,
      textAlign: widget.textAlign,
    );
    final hiddenSpoilers = [
      for (final spoiler in content.spoilerRanges)
        if (!_revealedSpoilers.contains(spoiler.index)) spoiler,
    ];
    final maskedSpoilers = content.scriptSegments.isEmpty
        ? hiddenSpoilers
        : [
            for (final spoiler in hiddenSpoilers)
              _MessageSpoilerRange(
                index: spoiler.index,
                start: content.paragraphOffset(spoiler.start),
                end: content.paragraphOffset(spoiler.end, isEnd: true),
                reason: spoiler.reason,
              ),
          ];
    // Hidden spoiler text is still laid out (transparent) so revealing it
    // doesn't reflow the bubble; excluding the paragraph from selection
    // keeps it from being selected or copied meanwhile.
    // A divider spans the paragraph, which is only as wide as its text.
    final sizedText = content.horizontalRules.isEmpty
        ? text
        : ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: _MessageParagraphContent.horizontalRuleMinWidth,
            ),
            child: text,
          );
    final paragraph = hiddenSpoilers.isEmpty
        ? sizedText
        : SelectionContainer.disabled(child: sizedText);
    if (content.quoteRanges.isEmpty &&
        content.codeBlockRanges.isEmpty &&
        content.mentionRanges.isEmpty &&
        content.horizontalRules.isEmpty &&
        hiddenSpoilers.isEmpty) {
      return paragraph;
    }

    final paragraphOffset = Offset(leftInset, verticalInset);
    return CustomPaint(
      painter: _MessageParagraphDecorationPainter(
        paragraphKey: _paragraphKey,
        paragraphOffset: paragraphOffset,
        content: content,
        style: widget.style,
        mentionColor: widget.mentionColor,
      ),
      foregroundPainter: hiddenSpoilers.isEmpty
          ? null
          : _SpoilerMaskPainter(
              paragraphKey: _paragraphKey,
              paragraphOffset: paragraphOffset,
              spoilers: maskedSpoilers,
              color:
                  widget.style.color ?? Theme.of(context).colorScheme.onSurface,
            ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          leftInset,
          verticalInset,
          rightInset,
          verticalInset,
        ),
        child: paragraph,
      ),
    );
  }

  TextSpan _buildSpan(_MessageParagraphContent content, AppFonts fonts) {
    final style = widget.style;
    final text = content.text;
    final trailingInset = widget.trailingInset;
    final trailingPlaceholder = trailingInset == null
        ? null
        : WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: SizedBox(width: trailingInset, height: 1),
          );
    final spoilerLabels = <int>{};
    if (content.runs.isEmpty &&
        content.linkRanges.isEmpty &&
        content.inlineImages.isEmpty) {
      if (trailingPlaceholder == null) {
        return TextSpan(text: text, style: style);
      }
      return TextSpan(
        style: style,
        children: [
          TextSpan(text: content.endsWithHorizontalRule ? '$text\n' : text),
          trailingPlaceholder,
        ],
      );
    }

    final children = <InlineSpan>[];
    var cursor = 0;
    if (content.runs.isNotEmpty) {
      final runs = content.runs;
      var index = 0;
      while (index < runs.length) {
        final run = runs[index];
        _addTextWithInlineImages(children, content, cursor, run.start);
        final segment = run.scriptIndex == null
            ? null
            : content.scriptSegments.firstWhere(
                (segment) =>
                    segment.start <= run.start && segment.end >= run.end,
              );
        if (segment == null) {
          children.add(_runSpan(content, run, style, fonts, spoilerLabels));
          cursor = run.end;
          index++;
          continue;
        }
        final scriptStyle = style.copyWith(
          fontSize: (style.fontSize ?? 14) * _scriptScale,
        );
        final scriptChildren = <InlineSpan>[];
        while (index < runs.length && runs[index].end <= segment.end) {
          scriptChildren.add(
            _runSpan(content, runs[index], scriptStyle, fonts, spoilerLabels),
          );
          index++;
        }
        children.add(
          _scriptSpan(
            withEmojiFont(
              TextSpan(style: scriptStyle, children: scriptChildren),
              fonts.emoji,
            ),
            superscript: segment.superscript,
          ),
        );
        cursor = segment.end;
      }
    } else {
      for (final link in content.linkRanges) {
        _addTextWithInlineImages(children, content, cursor, link.start);
        children.add(
          TextSpan(
            text: text.substring(link.start, link.end),
            style: _linkStyle(style, widget.linkColor),
            mouseCursor: SystemMouseCursors.click,
            recognizer: _linkRecognizer(link.url),
          ),
        );
        cursor = link.end;
      }
    }
    _addTextWithInlineImages(children, content, cursor, text.length);
    if (trailingPlaceholder != null) {
      // The code block background spans its widest line and a divider the
      // whole width, so a footer reserved on their line would be drawn over
      // them.
      if (content.endsWithCodeBlock || content.endsWithHorizontalRule) {
        children.add(const TextSpan(text: '\n'));
      }
      children.add(trailingPlaceholder);
    }
    return TextSpan(style: style, children: children);
  }

  static const double _scriptScale = 0.75;

  /// Raises or lowers [span] by a fraction of its own height while painting
  /// only, so that the line keeps its height and baseline at any text scale.
  WidgetSpan _scriptSpan(InlineSpan span, {required bool superscript}) {
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: FractionalTranslation(
        translation: Offset(0, superscript ? -0.35 : 0.22),
        child: Text.rich(span),
      ),
    );
  }

  TextSpan _runSpan(
    _MessageParagraphContent content,
    _MessageMarkupRun run,
    TextStyle style,
    AppFonts fonts,
    Set<int> spoilerLabels,
  ) {
    final text = content.text;
    var runStyle = _styleForMarkupRun(
      style,
      run,
      linkColor: widget.linkColor,
      monospaceFamily: fonts.monospace,
    );
    if (run.code &&
        run.backgroundColor == null &&
        !content.isInsideCodeBlock(run.start)) {
      runStyle = runStyle.copyWith(
        backgroundColor: (style.color ?? Colors.black).withValues(alpha: 0.15),
      );
    }
    final spoilerIndex = run.spoilerIndex;
    if (spoilerIndex != null && !_revealedSpoilers.contains(spoilerIndex)) {
      final spoiler = content.spoilerRanges.firstWhere(
        (range) => range.index == spoilerIndex,
      );
      return TextSpan(
        text: text.substring(run.start, run.end),
        style: _hiddenSpoilerStyle(runStyle),
        mouseCursor: SystemMouseCursors.click,
        recognizer: _spoilerRecognizer(spoilerIndex),
        semanticsLabel: spoilerLabels.add(spoilerIndex)
            ? spoiler.semanticsLabel(context.l10n)
            : '',
      );
    }
    if (spoilerIndex != null) {
      runStyle = runStyle.copyWith(
        backgroundColor: (style.color ?? Colors.black).withValues(alpha: 0.1),
      );
    }
    return TextSpan(
      text: text.substring(run.start, run.end),
      style: runStyle,
      mouseCursor: run.link || run.mention ? SystemMouseCursors.click : null,
      recognizer: run.link && run.linkUrl != null
          ? _linkRecognizer(run.linkUrl!)
          : run.mention && run.mentionUserId != null
          ? _mentionRecognizer(run.mentionUserId!)
          : null,
    );
  }

  /// Inline images never fall inside a markup run, so only the unstyled gaps
  /// between runs need to be split around them.
  void _addTextWithInlineImages(
    List<InlineSpan> children,
    _MessageParagraphContent content,
    int start,
    int end,
  ) {
    final text = content.text;
    var cursor = start;
    for (final image in content.inlineImages) {
      if (image.offset < start || image.offset >= end) {
        continue;
      }
      if (image.offset > cursor) {
        children.add(TextSpan(text: text.substring(cursor, image.offset)));
      }
      final inlineImage = _InlineMessageImage(
        image: image,
        fontSize: widget.style.fontSize ?? 14,
      );
      final spoilerIndex = image.spoilerIndex;
      children.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child:
              spoilerIndex == null || _revealedSpoilers.contains(spoilerIndex)
              ? inlineImage
              : GestureDetector(
                  onTap: () => _revealSpoiler(spoilerIndex),
                  child: Opacity(opacity: 0, child: inlineImage),
                ),
        ),
      );
      cursor = image.offset + 1;
    }
    if (cursor < end) {
      children.add(TextSpan(text: text.substring(cursor, end)));
    }
  }

  TapGestureRecognizer _linkRecognizer(String url) {
    final recognizer = TapGestureRecognizer()
      ..onTap = () {
        switch (MatrixLink.tryParse(url)) {
          case MatrixUserLink(:final userId) when widget.onMentionTap != null:
            widget.onMentionTap!(userId);
          case final link?:
            MatrixLinkRouter.instance.open(link);
          case null:
            final webUrl = _messageLinkUrl(url);
            if (webUrl != null) {
              launchUrl(
                Uri.parse(webUrl),
                mode: LaunchMode.externalApplication,
              );
            }
        }
      };
    _recognizers.add(recognizer);
    return recognizer;
  }

  TapGestureRecognizer _spoilerRecognizer(int index) {
    final recognizer = TapGestureRecognizer()
      ..onTap = () => _revealSpoiler(index);
    _recognizers.add(recognizer);
    return recognizer;
  }

  TapGestureRecognizer _mentionRecognizer(String userId) {
    final recognizer = TapGestureRecognizer()
      ..onTap = () => widget.onMentionTap?.call(userId);
    _recognizers.add(recognizer);
    return recognizer;
  }
}

/// A custom emoticon sized to the surrounding text, or another mxc image
/// bounded so it cannot dominate the message.
class _InlineMessageImage extends StatelessWidget {
  static const double _emoticonScale = 1.3;
  static const double _maxImageHeight = 128;

  final _MessageInlineImage image;
  final double fontSize;

  const _InlineMessageImage({required this.image, required this.fontSize});

  @override
  Widget build(BuildContext context) {
    final scaledFontSize = MediaQuery.textScalerOf(context).scale(fontSize);
    final height = image.isEmoticon
        ? scaledFontSize * _emoticonScale
        : _maxImageHeight;
    final picture = MxcImage(
      url: image.url,
      height: height,
      original: image.isEmoticon,
      semanticLabel: image.alt,
      retriesOnTap: true,
    );
    if (image.alt.isEmpty || !_supportsInlineMessageSelection) {
      return picture;
    }
    return Tooltip(message: image.alt, child: picture);
  }
}

/// The plain text of a paragraph plus the ranges that need styling or
/// decoration, resolved from either Matrix HTML or plain-text conventions.
class _MessageParagraphContent {
  static const double quoteInset = 14;
  static const double quoteStrokeWidth = 3;
  static const double codeBlockInset = 6;
  static const double codeBlockVerticalInset = 4;
  static const double horizontalRuleMinWidth = 96;

  final String text;
  final List<_MessageMarkupRun> runs;
  final List<_MessageTextRange> quoteRanges;
  final List<_MessageTextRange> codeBlockRanges;
  final List<_MessageLinkRange> linkRanges;
  final List<_MessageMentionRange> mentionRanges;
  final List<_MessageInlineImage> inlineImages;
  final List<_MessageSpoilerRange> spoilerRanges;
  final List<int> horizontalRules;
  final List<_MessageScriptSegment> scriptSegments;

  const _MessageParagraphContent({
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

  /// A message without `formatted_body` is shown exactly as typed: like
  /// Element, `> ` lines are not turned into quotes, so the sender and every
  /// reader see the same text.
  static _MessageParagraphContent resolve({
    required String text,
    required String? formattedText,
  }) {
    final markup = formattedText == null
        ? null
        : _MessageMarkupCache.instance.obtain(formattedText);
    if (markup == null) {
      return _MessageParagraphContent(
        text: text,
        runs: const [],
        quoteRanges: const [],
        codeBlockRanges: const [],
        linkRanges: _detectPlainTextLinks(text),
        mentionRanges: const [],
        inlineImages: const [],
        spoilerRanges: const [],
      );
    }
    return _MessageParagraphContent(
      text: markup.text,
      runs: markup.runs,
      quoteRanges: markup.quoteRanges,
      codeBlockRanges: markup.codeBlockRanges,
      linkRanges: markup.linkRanges,
      mentionRanges: markup.mentionRanges,
      inlineImages: markup.inlineImages,
      spoilerRanges: markup.spoilerRanges,
      horizontalRules: markup.horizontalRules,
      scriptSegments: markup.scriptSegments,
    );
  }

  /// Maps an offset into [text] to the laid-out paragraph, where each
  /// [scriptSegments] entry is a single placeholder; an [isEnd] offset inside
  /// a segment includes that placeholder.
  int paragraphOffset(int offset, {bool isEnd = false}) {
    var removed = 0;
    for (final segment in scriptSegments) {
      if (offset <= segment.start) {
        break;
      }
      if (offset >= segment.end) {
        removed += segment.end - segment.start - 1;
        continue;
      }
      return segment.start - removed + (isEnd ? 1 : 0);
    }
    return offset - removed;
  }

  TextSelection paragraphSelection(int start, int end) => TextSelection(
    baseOffset: paragraphOffset(start),
    extentOffset: paragraphOffset(end, isEnd: true),
  );

  bool get endsWithCodeBlock =>
      codeBlockRanges.isNotEmpty && codeBlockRanges.last.end == text.length;

  /// Whether the last line is the empty line of an `<hr>`.
  bool get endsWithHorizontalRule =>
      horizontalRules.isNotEmpty && horizontalRules.last == text.length;

  bool isInsideCodeBlock(int offset) {
    for (final range in codeBlockRanges) {
      if (offset >= range.start && offset < range.end) {
        return true;
      }
    }
    return false;
  }
}

class _MessageParagraphDecorationPainter extends CustomPainter {
  final GlobalKey paragraphKey;
  final Offset paragraphOffset;
  final _MessageParagraphContent content;
  final TextStyle style;
  final Color? mentionColor;

  const _MessageParagraphDecorationPainter({
    required this.paragraphKey,
    required this.paragraphOffset,
    required this.content,
    required this.style,
    required this.mentionColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paragraph = _findRenderParagraph(
      paragraphKey.currentContext?.findRenderObject(),
    );
    if (paragraph == null || !paragraph.hasSize) {
      return;
    }

    _paintCodeBlocks(canvas, paragraph);
    _paintMentions(canvas, paragraph);
    _paintQuotes(canvas, paragraph);
    _paintHorizontalRules(canvas, paragraph);
  }

  void _paintHorizontalRules(Canvas canvas, RenderParagraph paragraph) {
    if (content.horizontalRules.isEmpty) {
      return;
    }
    final paint = Paint()
      ..color = (style.color ?? Colors.black).withValues(alpha: 0.35)
      ..strokeWidth = 1;
    for (final offset in content.horizontalRules) {
      final position = TextPosition(offset: content.paragraphOffset(offset));
      final lineTop = paragraph.getOffsetForCaret(position, Rect.zero).dy;
      final lineHeight = paragraph.getFullHeightForCaret(position);
      final y = paragraphOffset.dy + lineTop + lineHeight / 2;
      canvas.drawLine(
        Offset(paragraphOffset.dx, y),
        Offset(paragraphOffset.dx + paragraph.size.width, y),
        paint,
      );
    }
  }

  RenderParagraph? _findRenderParagraph(RenderObject? root) {
    if (root == null || root is RenderParagraph) {
      return root as RenderParagraph?;
    }
    RenderParagraph? found;
    root.visitChildren((child) {
      found ??= _findRenderParagraph(child);
    });
    return found;
  }

  List<TextBox> _boxesFor(RenderParagraph paragraph, int start, int end) {
    return paragraph.getBoxesForSelection(
      content.paragraphSelection(start, end),
    );
  }

  Rect? _boundsOf(List<TextBox> boxes) {
    if (boxes.isEmpty) {
      return null;
    }
    var rect = boxes.first.toRect();
    for (final box in boxes.skip(1)) {
      rect = rect.expandToInclude(box.toRect());
    }
    return rect.shift(paragraphOffset);
  }

  void _paintCodeBlocks(Canvas canvas, RenderParagraph paragraph) {
    if (content.codeBlockRanges.isEmpty) {
      return;
    }
    final paint = Paint()
      ..color = (style.color ?? const Color(0xFF000000)).withValues(
        alpha: 0.15,
      );
    for (final range in content.codeBlockRanges) {
      final bounds = _boundsOf(_boxesFor(paragraph, range.start, range.end));
      if (bounds == null || bounds.isEmpty) {
        continue;
      }
      final rect = bounds.inflateXY(
        _MessageParagraphContent.codeBlockInset,
        _MessageParagraphContent.codeBlockVerticalInset,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(6)),
        paint,
      );
    }
  }

  void _paintMentions(Canvas canvas, RenderParagraph paragraph) {
    if (content.mentionRanges.isEmpty) {
      return;
    }
    const verticalPadding = 3.0;
    const horizontalPadding = 5.0;
    final paint = Paint()
      ..color =
          mentionColor ??
          (style.color ?? const Color(0xFF000000)).withValues(alpha: 0.18);
    for (final range in content.mentionRanges) {
      for (final box in _boxesFor(paragraph, range.start, range.end)) {
        final rect = box
            .toRect()
            .shift(paragraphOffset)
            .inflateXY(horizontalPadding, verticalPadding);
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, Radius.circular(rect.height / 2)),
          paint,
        );
      }
    }
  }

  void _paintQuotes(Canvas canvas, RenderParagraph paragraph) {
    if (content.quoteRanges.isEmpty) {
      return;
    }
    final paint = Paint()
      ..color = (style.color ?? Colors.black).withValues(alpha: 0.45)
      ..strokeWidth = _MessageParagraphContent.quoteStrokeWidth
      ..strokeCap = StrokeCap.round;
    final lineX = _MessageParagraphContent.quoteStrokeWidth / 2;
    for (final range in content.quoteRanges) {
      final bounds = _boundsOf(_boxesFor(paragraph, range.start, range.end));
      if (bounds == null) {
        continue;
      }
      final top = bounds.top + 1;
      final bottom = bounds.bottom - 1;
      if (bottom <= top) {
        continue;
      }
      canvas.drawLine(Offset(lineX, top), Offset(lineX, bottom), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _MessageParagraphDecorationPainter oldDelegate) {
    return oldDelegate.paragraphKey != paragraphKey ||
        oldDelegate.paragraphOffset != paragraphOffset ||
        oldDelegate.content != content ||
        oldDelegate.style != style ||
        oldDelegate.mentionColor != mentionColor;
  }
}

extension on Rect {
  Rect inflateXY(double dx, double dy) {
    return Rect.fromLTRB(left - dx, top - dy, right + dx, bottom + dy);
  }
}

final RegExp _plainTextUrlPattern = RegExp(
  r'(?:https?://|(?<![\w+.-])matrix:)[^\s<>"\)\]]+',
  caseSensitive: false,
);

final RegExp _trailingSentencePunctuation = RegExp(r'[.,;:!?]+$');

List<_MessageLinkRange> _detectPlainTextLinks(String text) {
  final links = <_MessageLinkRange>[];
  for (final match in _plainTextUrlPattern.allMatches(text)) {
    final candidate = match[0]!;
    if (!candidate.toLowerCase().startsWith('matrix:')) {
      links.add(
        _MessageLinkRange(start: match.start, end: match.end, url: candidate),
      );
      continue;
    }
    // Unlike a web URL, a `matrix:` URI is opened by the app itself, so
    // only one that names a room, event or user becomes a link, without the
    // punctuation that ends the sentence around it.
    final url = candidate.replaceFirst(_trailingSentencePunctuation, '');
    if (MatrixLink.tryParse(url) != null) {
      links.add(
        _MessageLinkRange(
          start: match.start,
          end: match.start + url.length,
          url: url,
        ),
      );
    }
  }
  return links;
}

/// Material's typography pins `decorationColor` to `onSurface`, so callers
/// that recolor the text (e.g. `onPrimary` bubbles) would otherwise get
/// near-invisible dark strike/underline strokes.
TextStyle _decoratedStyle(TextStyle style, List<TextDecoration> decorations) {
  return style.copyWith(
    decoration: TextDecoration.combine(decorations),
    decorationColor: style.color,
    decorationThickness: 1.6,
  );
}

TextStyle _linkStyle(TextStyle baseStyle, Color? linkColor) {
  return _decoratedStyle(
    baseStyle.copyWith(color: linkColor ?? baseStyle.color),
    const [TextDecoration.underline],
  );
}

TextStyle _styleForMarkupRun(
  TextStyle baseStyle,
  _MessageMarkupRun run, {
  Color? linkColor,
  required String monospaceFamily,
}) {
  final baseFontSize = baseStyle.fontSize ?? 14;
  final headingScale = switch (run.headingLevel) {
    1 => 1.6,
    2 => 1.45,
    3 => 1.3,
    4 => 1.18,
    5 => 1.08,
    6 => 1.0,
    _ => 1.0,
  };
  final decoration = <TextDecoration>[
    if (run.strike) TextDecoration.lineThrough,
    if (run.link || run.underline) TextDecoration.underline,
  ];

  final textColor =
      run.color ?? (run.link ? linkColor ?? baseStyle.color : baseStyle.color);
  final style = baseStyle.copyWith(
    color: run.spoilerLabel ? textColor?.withValues(alpha: 0.7) : textColor,
    fontFamily: run.code ? monospaceFamily : baseStyle.fontFamily,
    fontSize:
        baseFontSize *
        headingScale *
        (run.code ? 0.95 : 1.0) *
        (run.spoilerLabel ? 0.85 : 1.0),
    fontWeight: run.bold || run.headingLevel != null || run.mention
        ? FontWeight.w700
        : baseStyle.fontWeight,
    fontStyle: run.italic ? FontStyle.italic : baseStyle.fontStyle,
    height: run.headingLevel != null ? 1.2 : baseStyle.height,
    backgroundColor: run.backgroundColor,
  );
  return decoration.isEmpty ? style : _decoratedStyle(style, decoration);
}

/// Keeps the hidden text's metrics so the line layout doesn't change when it
/// is revealed; [_SpoilerMaskPainter] paints over it.
TextStyle _hiddenSpoilerStyle(TextStyle style) {
  final hidden = style.color?.withValues(alpha: 0);
  return style.copyWith(
    color: hidden,
    decorationColor: hidden,
    backgroundColor: hidden,
  );
}

class _MessageLinkRange {
  final int start;
  final int end;
  final String url;

  const _MessageLinkRange({
    required this.start,
    required this.end,
    required this.url,
  });
}

class _MessageMentionRange {
  final int start;
  final int end;
  final String userId;

  const _MessageMentionRange({
    required this.start,
    required this.end,
    required this.userId,
  });
}

/// [url] if tapping it can open something: a web page, or a Matrix link the
/// app opens itself.
String? _messageLinkUrl(String? url) {
  final trimmedUrl = url?.trim();
  if (trimmedUrl == null || trimmedUrl.isEmpty) {
    return null;
  }

  final uri = Uri.tryParse(trimmedUrl);
  if (uri == null) {
    return null;
  }

  return switch (uri.scheme.toLowerCase()) {
    'http' || 'https' when uri.host.isNotEmpty => trimmedUrl,
    'matrix' when MatrixLink.tryParse(trimmedUrl) != null => trimmedUrl,
    _ => null,
  };
}

String? _mentionedUserId(String? url) => switch (url) {
  final url? => switch (MatrixLink.tryParse(url)) {
    MatrixUserLink(:final userId) => userId,
    _ => null,
  },
  null => null,
};

class _MessageDocumentView extends StatelessWidget {
  final _MessageDocument document;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final String? spoilerScope;
  final _MessageDetailsScope? detailsScope;
  final int quoteDepth;

  const _MessageDocumentView({
    required this.document,
    required this.style,
    required this.textAlign,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.spoilerScope,
    this.detailsScope,
    this.quoteDepth = 0,
  });

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    for (var index = 0; index < document.blocks.length; index++) {
      if (children.isNotEmpty) {
        children.add(const SizedBox(height: _MessageDocument.blockSpacing));
      }
      final block = document.blocks[index];
      final blockScope = spoilerScope == null ? null : '$spoilerScope/$index';
      if (block.table case final table?) {
        children.add(
          _MessageTable(
            table: table,
            style: style,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            spoilerScope: blockScope,
          ),
        );
      } else if (block.quote case final quote?) {
        children.add(
          _MessageQuoteBlock(
            depth: quoteDepth + 1,
            color: style.color,
            child: _nested(quote, blockScope, quoteDepth: quoteDepth + 1),
          ),
        );
      } else if (block.details case final details?) {
        children.add(
          _MessageDetailsBlock(
            details: details,
            style: style,
            textAlign: textAlign,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            scope: blockScope,
            detailsScope: detailsScope,
            body: _nested(details.body, blockScope, quoteDepth: quoteDepth),
          ),
        );
      } else {
        final markup = block.markup!;
        children.add(
          _MessageParagraph(
            text: markup.text,
            formattedText: block.html,
            style: style,
            textAlign: textAlign,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            spoilerScope: blockScope,
          ),
        );
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }

  _MessageDocumentView _nested(
    _MessageDocument document,
    String? scope, {
    required int quoteDepth,
  }) {
    return _MessageDocumentView(
      document: document,
      style: style,
      textAlign: textAlign,
      onMentionTap: onMentionTap,
      mentionColor: mentionColor,
      linkColor: linkColor,
      spoilerScope: scope,
      detailsScope: detailsScope,
      quoteDepth: quoteDepth,
    );
  }
}

/// A quote bar beside [child], indented one level per nested quote. Beyond
/// [maxIndentedDepth] levels further quotes add no more indentation, so that
/// deep nesting keeps room for the text on a phone.
class _MessageQuoteBlock extends StatelessWidget {
  static const int maxIndentedDepth = 5;

  final int depth;
  final Color? color;
  final Widget child;

  const _MessageQuoteBlock({
    required this.depth,
    required this.color,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (depth > maxIndentedDepth) {
      return child;
    }
    return CustomPaint(
      painter: _QuoteBarPainter(
        (color ?? Theme.of(context).colorScheme.onSurface).withValues(
          alpha: 0.45,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.only(
          left: _MessageParagraphContent.quoteInset,
        ),
        child: child,
      ),
    );
  }
}

/// Draws the same bar as a quote inside a paragraph, along the whole height.
class _QuoteBarPainter extends CustomPainter {
  final Color color;

  const _QuoteBarPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    const strokeWidth = _MessageParagraphContent.quoteStrokeWidth;
    const top = 1.0;
    final bottom = size.height - 1;
    if (bottom <= top) {
      return;
    }
    canvas.drawLine(
      const Offset(strokeWidth / 2, top),
      Offset(strokeWidth / 2, bottom),
      Paint()
        ..color = color
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _QuoteBarPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Identifies a message across timelines, so that the same event shows its
/// `<details>` expanded in the room and in a thread alike. A local echo is
/// known by its transaction id until the server assigns the event id.
class _MessageDetailsScope {
  final String roomId;
  final String? eventId;
  final String? transactionId;
  final String messageId;

  const _MessageDetailsScope({
    required this.roomId,
    required this.eventId,
    required this.transactionId,
    required this.messageId,
  });

  factory _MessageDetailsScope.of(String roomId, ChatMessage message) =>
      _MessageDetailsScope(
        roomId: roomId,
        eventId: message.eventId,
        transactionId: message.transactionId,
        messageId: message.id,
      );

  String? get _eventKey => switch (eventId) {
    final eventId? => '$roomId/event/$eventId',
    null => null,
  };

  String? get _transactionKey => switch (transactionId) {
    final transactionId? => '$roomId/transaction/$transactionId',
    null => null,
  };

  /// The key state is written under: the event id once known.
  String get _primaryKey =>
      _eventKey ?? _transactionKey ?? '$roomId/item/$messageId';

  @override
  bool operator ==(Object other) =>
      other is _MessageDetailsScope &&
      other.roomId == roomId &&
      other.eventId == eventId &&
      other.transactionId == transactionId &&
      other.messageId == messageId;

  @override
  int get hashCode => Object.hash(roomId, eventId, transactionId, messageId);
}

/// `<details>` the user expanded during this app session, by message and
/// [_MessageDetailsData.identity], so they stay open when the bubble is
/// rebuilt after scrolling out of view and every bubble showing the same
/// message follows a toggle.
class _ExpandedDetails extends ChangeNotifier {
  static const int _maxMessages = 2048;
  static final _ExpandedDetails instance = _ExpandedDetails._();

  final LinkedHashMap<String, Set<String>> _expanded =
      LinkedHashMap<String, Set<String>>();

  _ExpandedDetails._();

  void clear() {
    _expanded.clear();
  }

  bool isExpanded(_MessageDetailsScope scope, String identity) =>
      _expanded[scope._primaryKey]?.contains(identity) ?? false;

  /// Moves what was expanded while [scope] was a local echo to its event,
  /// where bubbles of the event in other timelines look for it.
  void adoptLocalEcho(_MessageDetailsScope scope) {
    final eventKey = scope._eventKey;
    final transactionKey = scope._transactionKey;
    if (eventKey == null || transactionKey == null) {
      return;
    }
    final identities = _expanded.remove(transactionKey);
    if (identities == null) {
      return;
    }
    (_expanded[eventKey] ??= <String>{}).addAll(identities);
    // Called while building; bubbles built before this one learn of it
    // once the frame is done.
    SchedulerBinding.instance.addPostFrameCallback((_) => notifyListeners());
  }

  void setExpanded(_MessageDetailsScope scope, String identity, bool expanded) {
    final key = scope._primaryKey;
    final identities = _expanded.remove(key) ?? <String>{};
    if (expanded) {
      identities.add(identity);
    } else {
      identities.remove(identity);
    }
    if (identities.isNotEmpty) {
      _expanded[key] = identities;
    }
    while (_expanded.length > _maxMessages) {
      _expanded.remove(_expanded.keys.first);
    }
    notifyListeners();
  }
}

/// A `<details>` element: collapsed to its summary until the summary is
/// activated by tap, click, Enter or Space.
class _MessageDetailsBlock extends StatefulWidget {
  final _MessageDetailsData details;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final String? scope;
  final _MessageDetailsScope? detailsScope;
  final Widget body;

  const _MessageDetailsBlock({
    required this.details,
    required this.style,
    required this.textAlign,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.scope,
    this.detailsScope,
    required this.body,
  });

  @override
  State<_MessageDetailsBlock> createState() => _MessageDetailsBlockState();
}

class _MessageDetailsBlockState extends State<_MessageDetailsBlock> {
  late bool _expanded;

  bool get _storedExpanded {
    final scope = widget.detailsScope;
    return scope != null &&
        _ExpandedDetails.instance.isExpanded(scope, widget.details.identity);
  }

  @override
  void initState() {
    super.initState();
    _adoptLocalEcho();
    _expanded = _storedExpanded;
    _ExpandedDetails.instance.addListener(_handleStoredChange);
  }

  @override
  void didUpdateWidget(covariant _MessageDetailsBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.detailsScope != widget.detailsScope ||
        oldWidget.details.identity != widget.details.identity) {
      _adoptLocalEcho();
      _expanded = _storedExpanded;
    }
  }

  void _adoptLocalEcho() {
    if (widget.detailsScope case final scope?) {
      _ExpandedDetails.instance.adoptLocalEcho(scope);
    }
  }

  @override
  void dispose() {
    _ExpandedDetails.instance.removeListener(_handleStoredChange);
    super.dispose();
  }

  /// Follows a toggle of the same `<details>` in another bubble, such as the
  /// thread root shown both in the room and in its thread.
  void _handleStoredChange() {
    if (widget.detailsScope == null) {
      return;
    }
    final expanded = _storedExpanded;
    if (expanded != _expanded) {
      _setExpanded(expanded);
    }
  }

  void _toggle() {
    final expanded = !_expanded;
    final scope = widget.detailsScope;
    if (scope != null) {
      _ExpandedDetails.instance.setExpanded(
        scope,
        widget.details.identity,
        expanded,
      );
    }
    _setExpanded(expanded);
  }

  void _setExpanded(bool expanded) {
    _HistoryViewportItem.keepInPlace(context);
    setState(() => _expanded = expanded);
  }

  @override
  Widget build(BuildContext context) {
    final style = widget.style;
    final details = widget.details;
    final summaryHtml = details.summaryHtml;
    final summary = summaryHtml == null
        ? Text(context.l10n.messageDetailsFallbackSummary, style: style)
        : _MessageParagraph(
            text: details.summaryMarkup!.text,
            formattedText: summaryHtml,
            style: style,
            textAlign: widget.textAlign,
            onMentionTap: widget.onMentionTap,
            mentionColor: widget.mentionColor,
            linkColor: widget.linkColor,
            spoilerScope: widget.scope == null
                ? null
                : '${widget.scope}/summary',
          );
    final fontSize = MediaQuery.textScalerOf(context)
        .scale(style.fontSize ?? 14);
    final toggle = Semantics(
      button: true,
      expanded: _expanded,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: _toggle,
          borderRadius: BorderRadius.circular(6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedRotation(
                turns: _expanded ? 0.25 : 0,
                duration: const Duration(milliseconds: 150),
                child: Icon(
                  Icons.arrow_right,
                  size: fontSize * 1.4,
                  color: style.color,
                ),
              ),
              Flexible(child: summary),
            ],
          ),
        ),
      ),
    );
    if (!_expanded) {
      return toggle;
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        toggle,
        const SizedBox(height: _MessageDocument.blockSpacing / 2),
        widget.body,
      ],
    );
  }
}

class _MessageTable extends StatelessWidget {
  static const double _minimumColumnWidth = 96;
  static const double _maximumColumnWidth = 240;
  static const double _horizontalCellPadding = 10;

  final _MessageTableData table;
  final TextStyle style;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final String? spoilerScope;

  const _MessageTable({
    required this.table,
    required this.style,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.spoilerScope,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textScaler = MediaQuery.textScalerOf(context);
    final scaledFontSize = textScaler.scale(style.fontSize ?? 14);
    final preferredWidths = List<double>.generate(table.columnCount, (column) {
      var longestCell = 0;
      for (final row in table.rows) {
        if (column < row.cells.length) {
          longestCell = math.max(
            longestCell,
            row.cells[column].markup.text.runes.length,
          );
        }
      }
      return (longestCell * scaledFontSize * 0.58 + _horizontalCellPadding * 2)
          .clamp(_minimumColumnWidth, _maximumColumnWidth)
          .toDouble();
    });

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : preferredWidths.fold<double>(0, (sum, width) => sum + width);
        final preferredTableWidth = preferredWidths.fold<double>(
          0,
          (sum, width) => sum + width,
        );
        final tableWidth = math.max(availableWidth, preferredTableWidth);
        final extraWidth = tableWidth > preferredTableWidth
            ? (tableWidth - preferredTableWidth) / table.columnCount
            : 0.0;
        final columnWidths = <int, TableColumnWidth>{
          for (var index = 0; index < table.columnCount; index++)
            index: FixedColumnWidth(preferredWidths[index] + extraWidth),
        };
        final borderColor = (style.color ?? colorScheme.onSurface).withValues(
          alpha: 0.28,
        );

        return Semantics(
          container: true,
          label: context.l10n.messageTableSemantics(
            table.rows.length,
            table.columnCount,
          ),
          child: Scrollbar(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: tableWidth,
                child: Table(
                  border: TableBorder.all(color: borderColor, width: 0.8),
                  columnWidths: columnWidths,
                  defaultVerticalAlignment: TableCellVerticalAlignment.middle,
                  children: [
                    for (
                      var rowIndex = 0;
                      rowIndex < table.rows.length;
                      rowIndex++
                    )
                      _buildRow(table.rows[rowIndex], rowIndex, colorScheme),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  TableRow _buildRow(
    _MessageTableRow row,
    int rowIndex,
    ColorScheme colorScheme,
  ) {
    final fallbackColor = style.color ?? colorScheme.onSurface;
    final rowHasHeaders = row.cells.any((cell) => cell.isHeader);
    final backgroundColor = rowHasHeaders
        ? fallbackColor.withValues(alpha: 0.14)
        : rowIndex.isOdd
        ? fallbackColor.withValues(alpha: 0.045)
        : fallbackColor.withValues(alpha: 0);

    return TableRow(
      decoration: BoxDecoration(color: backgroundColor),
      children: [
        for (var column = 0; column < table.columnCount; column++)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: _horizontalCellPadding,
              vertical: 8,
            ),
            child: column < row.cells.length
                ? _buildCell(row.cells[column], rowIndex, column)
                : const SizedBox.shrink(),
          ),
      ],
    );
  }

  Widget _buildCell(_MessageTableCell cell, int row, int column) {
    return _MessageParagraph(
      text: cell.markup.text,
      formattedText: cell.html,
      style: cell.isHeader
          ? style.copyWith(fontWeight: FontWeight.w700)
          : style,
      onMentionTap: onMentionTap,
      mentionColor: mentionColor,
      linkColor: linkColor,
      spoilerScope: spoilerScope == null ? null : '$spoilerScope/$row.$column',
    );
  }
}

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

  double get additionalEstimatedHeight {
    if (!hasBlocks) {
      return 0;
    }
    var height = math.max(0, blocks.length - 1) * blockSpacing;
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
  final String? html;
  final _MessageMarkup? markup;
  final _MessageTableData? table;
  final _MessageDocument? quote;
  final _MessageDetailsData? details;

  const _MessageDocumentBlock.text({required this.html, required this.markup})
    : table = null,
      quote = null,
      details = null;

  const _MessageDocumentBlock.table(this.table)
    : html = null,
      markup = null,
      quote = null,
      details = null;

  const _MessageDocumentBlock.quote(this.quote)
    : html = null,
      markup = null,
      table = null,
      details = null;

  const _MessageDocumentBlock.details(this.details)
    : html = null,
      markup = null,
      table = null,
      quote = null;
}

/// A `<details>` element; [summaryHtml] is null when it has no non-empty
/// `<summary>`.
class _MessageDetailsData {
  /// Tells this `<details>` apart from the others in its message by its
  /// content, so that an edit that changes or inserts a `<details>` doesn't
  /// open the new one where an expanded one was.
  final String identity;
  final String? summaryHtml;
  final _MessageMarkup? summaryMarkup;
  final _MessageDocument body;

  const _MessageDetailsData({
    required this.identity,
    required this.summaryHtml,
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
  final String html;
  final _MessageMarkup markup;
  final bool isHeader;

  const _MessageTableCell({
    required this.html,
    required this.markup,
    required this.isHeader,
  });
}

class _MessageDocumentCache {
  static const int _maxEntries = 512;
  static final _MessageDocumentCache instance = _MessageDocumentCache._();

  final LinkedHashMap<String, _MessageDocument> _documents =
      LinkedHashMap<String, _MessageDocument>();

  _MessageDocumentCache._();

  _MessageDocument obtain(String html) {
    final cached = _documents.remove(html);
    if (cached != null) {
      _documents[html] = cached;
      return cached;
    }

    final document = _MessageDocumentParser(html).parse();
    _documents[html] = document;
    while (_documents.length > _maxEntries) {
      _documents.remove(_documents.keys.first);
    }
    return document;
  }
}

class _HtmlTag {
  final int start;
  final int end;
  final String name;
  final bool isClosing;

  const _HtmlTag({
    required this.start,
    required this.end,
    required this.name,
    required this.isClosing,
  });
}

/// The tags of [html] in order, skipping elements that are dropped with
/// their content, such as the reply fallback.
Iterable<_HtmlTag> _htmlTags(String html) sync* {
  var index = 0;
  while (true) {
    final open = html.indexOf('<', index);
    if (open == -1) {
      return;
    }
    final close = html.indexOf('>', open + 1);
    if (close == -1) {
      return;
    }
    final rawTag = html.substring(open + 1, close);
    final droppedEnd = _endOfDroppedHtmlElement(html, rawTag, close + 1);
    if (droppedEnd != null) {
      index = droppedEnd;
      continue;
    }
    final trimmed = rawTag.trim();
    final isClosing = trimmed.startsWith('/');
    final name = _htmlTagName(
      isClosing ? trimmed.substring(1).trimLeft() : trimmed,
    ).toLowerCase();
    if (name.isNotEmpty) {
      yield _HtmlTag(
        start: open,
        end: close + 1,
        name: name,
        isClosing: isClosing,
      );
    }
    index = close + 1;
  }
}

class _MessageDocumentParser {
  static const Set<String> _blockElements = {'table', 'details', 'blockquote'};

  /// Inline elements whose formatting applies to every block split out of
  /// them, most importantly a spoiler wrapping a quote or `<details>`.
  static const Set<String> _inheritedElements = {
    'a',
    'b',
    'code',
    'del',
    'em',
    'font',
    'i',
    'ins',
    's',
    'span',
    'strike',
    'strong',
    'sub',
    'sup',
    'u',
  };

  static final RegExp _rowPattern = RegExp(
    r'<tr(?:\s[^>]*)?>(.*?)</tr\s*>',
    caseSensitive: false,
    dotAll: true,
  );
  static final RegExp _cellPattern = RegExp(
    r'<(th|td)(?:\s[^>]*)?>(.*?)</(?:th|td)\s*>',
    caseSensitive: false,
    dotAll: true,
  );
  static final RegExp _tableHeadPattern = RegExp(
    r'<thead(?:\s[^>]*)?>(.*?)</thead\s*>',
    caseSensitive: false,
    dotAll: true,
  );

  final String html;

  /// How often each `<details>` content was seen so far, which tells apart
  /// identical `<details>` in one message.
  final Map<String, int> _detailsOccurrences = {};

  _MessageDocumentParser(this.html);

  _MessageDocument parse() {
    final blocks = _needsBlocks() ? _parseBlocks(html) : null;
    if (blocks == null || blocks.isEmpty) {
      final markup = _MessageMarkupCache.instance.obtain(html);
      return _MessageDocument([
        _MessageDocumentBlock.text(html: html, markup: markup),
      ]);
    }
    return _MessageDocument(List.unmodifiable(blocks));
  }

  /// A single paragraph paints quote bars beside its lines but cannot indent
  /// them, so nested quotes need blocks just like tables and `<details>`.
  bool _needsBlocks() {
    var quoteDepth = 0;
    for (final tag in _htmlTags(html)) {
      switch (tag.name) {
        case 'table' || 'details':
          if (!tag.isClosing) {
            return true;
          }
        case 'blockquote':
          quoteDepth += tag.isClosing ? -1 : 1;
          if (quoteDepth > 1) {
            return true;
          }
      }
    }
    return false;
  }

  /// Splits [fragment] into blocks; each block's HTML is prefixed with the
  /// opening tags of the inline elements enclosing it, starting with
  /// [inherited], so that formatting and spoilers outside a block still apply
  /// inside it.
  List<_MessageDocumentBlock> _parseBlocks(
    String fragment, {
    String inherited = '',
  }) {
    final blocks = <_MessageDocumentBlock>[];
    final openInline = <(String, String)>[];
    String enclosing() =>
        inherited + openInline.map((element) => element.$2).join();
    var textStart = 0;
    var textPrefix = inherited;
    final tags = _htmlTags(fragment).iterator;
    while (tags.moveNext()) {
      final start = tags.current;
      if (_inheritedElements.contains(start.name)) {
        _trackInlineElement(openInline, fragment, start);
        continue;
      }
      if (start.isClosing || !_blockElements.contains(start.name)) {
        continue;
      }
      final end = _matchingEndTag(tags, start.name);
      final contentEnd = end?.start ?? fragment.length;
      final elementEnd = end?.end ?? fragment.length;
      _appendTextBlock(
        blocks,
        textPrefix,
        fragment.substring(textStart, start.start),
      );
      final prefix = enclosing();
      final content = fragment.substring(start.end, contentEnd);
      switch (start.name) {
        case 'table':
          final table = _parseTable(content, prefix);
          if (table == null) {
            _appendTextBlock(
              blocks,
              prefix,
              fragment.substring(start.start, elementEnd),
            );
          } else {
            blocks.add(_MessageDocumentBlock.table(table));
          }
        case 'blockquote':
          final body = _parseBlocks(content, inherited: prefix);
          if (body.isNotEmpty) {
            blocks.add(
              _MessageDocumentBlock.quote(
                _MessageDocument(List.unmodifiable(body)),
              ),
            );
          }
        case 'details':
          blocks.add(
            _MessageDocumentBlock.details(_parseDetails(content, prefix)),
          );
      }
      textStart = elementEnd;
      textPrefix = prefix;
    }
    _appendTextBlock(blocks, textPrefix, fragment.substring(textStart));
    return blocks;
  }

  void _trackInlineElement(
    List<(String, String)> openInline,
    String fragment,
    _HtmlTag tag,
  ) {
    if (tag.isClosing) {
      final index = openInline.lastIndexWhere(
        (element) => element.$1 == tag.name,
      );
      if (index != -1) {
        openInline.removeRange(index, openInline.length);
      }
      return;
    }
    final rawTag = fragment.substring(tag.start, tag.end);
    if (rawTag.endsWith('/>')) {
      return;
    }
    // A carried spoiler masks the block without repeating its reason, which
    // is already shown once where the spoiler starts.
    final carried = tag.name == 'span' && _spoilerAttribute.hasMatch(rawTag)
        ? '<span data-mx-spoiler>'
        : rawTag;
    openInline.add((tag.name, carried));
  }

  static final RegExp _spoilerAttribute = RegExp(
    r'\sdata-mx-spoiler(?=[\s=/>])',
    caseSensitive: false,
  );

  /// Advances [tags] to the end tag closing an already opened [name]
  /// element, or to the end when it is never closed.
  _HtmlTag? _matchingEndTag(Iterator<_HtmlTag> tags, String name) {
    var depth = 1;
    while (tags.moveNext()) {
      final tag = tags.current;
      if (tag.name != name) {
        continue;
      }
      depth += tag.isClosing ? -1 : 1;
      if (depth == 0) {
        return tag;
      }
    }
    return null;
  }

  _MessageDetailsData _parseDetails(String content, String prefix) {
    final occurrence = _detailsOccurrences[content] ?? 0;
    _detailsOccurrences[content] = occurrence + 1;
    final identity = '${content.length}:${content.hashCode}:$occurrence';
    final tags = _htmlTags(content).iterator;
    var nestedDetails = 0;
    while (tags.moveNext()) {
      final tag = tags.current;
      if (tag.name == 'details') {
        nestedDetails += tag.isClosing ? -1 : 1;
        continue;
      }
      if (tag.name != 'summary' || tag.isClosing || nestedDetails > 0) {
        continue;
      }
      final end = _matchingEndTag(tags, 'summary');
      final summaryHtml = content.substring(
        tag.end,
        end?.start ?? content.length,
      );
      final bodyHtml =
          content.substring(0, tag.start) +
          (end == null ? '' : content.substring(end.end));
      final prefixedSummary = prefix + summaryHtml;
      final summaryMarkup = _MessageMarkupCache.instance.obtain(
        prefixedSummary,
      );
      final hasSummary = summaryMarkup.text.trim().isNotEmpty;
      return _MessageDetailsData(
        identity: identity,
        summaryHtml: hasSummary ? prefixedSummary : null,
        summaryMarkup: hasSummary ? summaryMarkup : null,
        body: _MessageDocument(
          List.unmodifiable(_parseBlocks(bodyHtml, inherited: prefix)),
        ),
      );
    }
    return _MessageDetailsData(
      identity: identity,
      summaryHtml: null,
      summaryMarkup: null,
      body: _MessageDocument(
        List.unmodifiable(_parseBlocks(content, inherited: prefix)),
      ),
    );
  }

  void _appendTextBlock(
    List<_MessageDocumentBlock> blocks,
    String prefix,
    String fragment,
  ) {
    if (fragment.isEmpty) {
      return;
    }
    final html = prefix + fragment;
    final markup = _MessageMarkupCache.instance.obtain(html);
    if (markup.text.trim().isEmpty && markup.horizontalRules.isEmpty) {
      return;
    }
    blocks.add(_MessageDocumentBlock.text(html: html, markup: markup));
  }

  _MessageTableData? _parseTable(String tableHtml, String prefix) {
    final rows = <_MessageTableRow>[];
    final tableHeadRanges = _tableHeadPattern
        .allMatches(tableHtml)
        .map((match) => _MessageTextRange(start: match.start, end: match.end))
        .toList(growable: false);
    var columnCount = 0;
    for (final rowMatch in _rowPattern.allMatches(tableHtml)) {
      final cells = <_MessageTableCell>[];
      final rowHtml = rowMatch.group(1)!;
      final isHeaderRow = tableHeadRanges.any(
        (range) => rowMatch.start >= range.start && rowMatch.end <= range.end,
      );
      for (final cellMatch in _cellPattern.allMatches(rowHtml)) {
        final cellHtml = prefix + cellMatch.group(2)!;
        final markup = _MessageMarkupCache.instance.obtain(cellHtml);
        cells.add(
          _MessageTableCell(
            html: cellHtml,
            markup: markup,
            isHeader: isHeaderRow || cellMatch.group(1)!.toLowerCase() == 'th',
          ),
        );
      }
      if (cells.isNotEmpty) {
        columnCount = math.max(columnCount, cells.length);
        rows.add(_MessageTableRow(List.unmodifiable(cells)));
      }
    }
    if (rows.isEmpty || columnCount == 0) {
      return null;
    }
    return _MessageTableData(
      rows: List.unmodifiable(rows),
      columnCount: columnCount,
    );
  }
}

class _MessageMarkup {
  final String text;
  final List<_MessageMarkupRun> runs;
  final List<_MessageTextRange> quoteRanges;
  final List<_MessageTextRange> codeBlockRanges;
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

class _MessageMarkupCache {
  static const int _maxEntries = 1024;
  static final _MessageMarkupCache instance = _MessageMarkupCache._();

  final LinkedHashMap<String, _MessageMarkup> _markups =
      LinkedHashMap<String, _MessageMarkup>();

  _MessageMarkupCache._();

  _MessageMarkup obtain(String html) {
    final cached = _markups.remove(html);
    if (cached != null) {
      _markups[html] = cached;
      return cached;
    }

    final markup = _MessageHtmlParser(html).parse();
    _markups[html] = markup;
    while (_markups.length > _maxEntries) {
      _markups.remove(_markups.keys.first);
    }
    return markup;
  }

  String plainText(String html) {
    return obtain(html).text;
  }
}

@visibleForTesting
Widget messageTextForTesting({
  required String text,
  String? formattedText,
  required TextStyle style,
  Color? linkColor,
  String? spoilerScope,
  String roomId = '!room:localhost',
  ChatMessage? message,
  double? trailingInset,
  bool selectable = false,
}) {
  return _MessageText(
    text: text,
    formattedText: formattedText,
    style: style,
    linkColor: linkColor,
    spoilerScope: spoilerScope,
    detailsScope: message == null
        ? null
        : _MessageDetailsScope.of(roomId, message),
    trailingInset: trailingInset,
    selectable: selectable,
  );
}

/// The spoilers of [html] as `(text, reason)` pairs, in document order.
@visibleForTesting
List<({String text, String reason})> parseMessageSpoilersForTesting(
  String html,
) {
  final markup = _MessageHtmlParser(html).parse();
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
  return _MessageHtmlParser(html).parse().horizontalRules;
}

@visibleForTesting
String parseMessageHtmlForTesting(String html) {
  return _MessageHtmlParser(html).parse().text;
}

/// The links of [html] that can be opened, as `(text, url)` records.
@visibleForTesting
List<(String, String)> parseMessageHtmlLinksForTesting(String html) {
  final markup = _MessageHtmlParser(html).parse();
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
  return _MessageHtmlParser(html)
      .parse()
      .inlineImages
      .map((image) => (image.offset, image.url, image.alt, image.isEmoticon))
      .toList(growable: false);
}

@visibleForTesting
bool isShortEmoticonOnlyHtmlForTesting(String html) {
  return _MessageHtmlParser(html).parse().isShortEmoticonOnly;
}

/// Elements whose text is code or metadata rather than message content.
/// Their content ends at the first matching end tag, as in HTML.
const Set<String> _rawTextHtmlElements = {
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

/// Elements dropped together with everything nested in them; `mx-reply`
/// holds a reply fallback, which the reply preview already shows.
const Set<String> _droppedHtmlElements = {'mx-reply', 'template'};

String _htmlTagName(String body) {
  final match = RegExp(r'^[A-Za-z][A-Za-z0-9-]*').firstMatch(body);
  return match?.group(0) ?? '';
}

/// Where parsing of [html] resumes when the tag opened by [rawTag] starts an
/// element that is dropped with its content, or null for any other tag.
int? _endOfDroppedHtmlElement(String html, String rawTag, int contentStart) {
  final trimmed = rawTag.trim();
  if (trimmed.startsWith('/') || trimmed.startsWith('!')) {
    return null;
  }
  final tagName = _htmlTagName(trimmed).toLowerCase();
  final isRawText = _rawTextHtmlElements.contains(tagName);
  if (!isRawText && !_droppedHtmlElements.contains(tagName)) {
    return null;
  }
  if (trimmed.endsWith('/') && !isRawText) {
    return contentStart;
  }
  final tags = RegExp(
    '<(/?)${RegExp.escape(tagName)}(?=[\\s/>])',
    caseSensitive: false,
  );
  var depth = 1;
  for (final match in tags.allMatches(html, contentStart)) {
    if (match.group(1)!.isNotEmpty) {
      depth--;
    } else if (!isRawText) {
      depth++;
    }
    if (depth == 0) {
      final tagEnd = html.indexOf('>', match.end);
      return tagEnd == -1 ? html.length : tagEnd + 1;
    }
  }
  return html.length;
}

class _MessageHtmlParser {
  static const List<String> _unorderedListMarkers = ['•', '◦', '▪'];

  static final RegExp _collapsibleWhitespace = RegExp(r'[ \t\n\r\f]+');
  static final RegExp _hexColor = RegExp(r'^#([0-9a-fA-F]{6}|[0-9a-fA-F]{3})$');

  final String html;
  final StringBuffer _buffer = StringBuffer();
  final List<_MessageMarkupRun> _runs = [];
  final List<_MessageTextRange> _quoteRanges = [];
  final List<_MessageTextRange> _codeBlockRanges = [];
  final List<_MessageInlineImage> _inlineImages = [];
  final List<_MessageMarkupStyle> _styleStack = [const _MessageMarkupStyle()];
  final List<int> _quoteStartStack = [];
  final List<int> _codeBlockStartStack = [];
  final List<_MessageListContext> _listStack = [];
  final List<String> _spoilerReasons = [];
  final List<int> _horizontalRules = [];
  int _scriptCount = 0;

  /// The buffer length right after the empty line of the last `<hr>`, which
  /// already separates it from the next block.
  int? _horizontalRuleEnd;

  _MessageHtmlParser(this.html);

  _MessageMarkup parse() {
    var index = 0;
    while (index < html.length) {
      final char = html.codeUnitAt(index);
      if (char == 0x3c) {
        final tagEnd = html.indexOf('>', index + 1);
        if (tagEnd == -1) {
          _appendHtmlText(html.substring(index));
          break;
        }
        final rawTag = html.substring(index + 1, tagEnd);
        index = tagEnd + 1;
        final droppedEnd = _endOfDroppedHtmlElement(html, rawTag, index);
        if (droppedEnd != null) {
          index = droppedEnd;
          continue;
        }
        _handleTag(rawTag);
      } else {
        final nextTag = html.indexOf('<', index);
        final end = nextTag == -1 ? html.length : nextTag;
        _appendHtmlText(html.substring(index, end));
        index = end;
      }
    }
    while (_quoteStartStack.isNotEmpty) {
      _closeQuoteRange();
    }
    while (_codeBlockStartStack.isNotEmpty) {
      _closeCodeBlockRange();
    }

    // A trailing `<hr>` keeps its empty line, the last line of the text.
    final text = _trimTrailingNewlines(
      _buffer.toString(),
      minLength: _horizontalRules.lastOrNull ?? 0,
    );
    final runs = _runs
        .where((run) => run.start < run.end && run.start < text.length)
        .map((run) {
          final linkUrl = run.link ? _messageLinkUrl(run.linkUrl) : null;
          return _MessageMarkupRun(
            start: run.start,
            end: run.end.clamp(0, text.length).toInt(),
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
        .where((run) => run.start < run.end)
        .toList(growable: false);
    final quoteRanges = _quoteRanges
        .where((range) => range.start < range.end && range.start < text.length)
        .map(
          (range) => _MessageTextRange(
            start: range.start,
            end: range.end.clamp(0, text.length).toInt(),
          ),
        )
        .where((range) => range.start < range.end)
        .toList(growable: false);
    final codeBlockRanges = _codeBlockRanges
        .where((range) => range.start < range.end && range.start < text.length)
        .map(
          (range) => _MessageTextRange(
            start: range.start,
            end: range.end.clamp(0, text.length).toInt(),
          ),
        )
        .where((range) => range.start < range.end)
        .toList(growable: false);
    final linkRanges = runs
        .where((run) => run.link && run.linkUrl != null)
        .map(
          (run) => _MessageLinkRange(
            start: run.start,
            end: run.end,
            url: run.linkUrl!,
          ),
        )
        .toList(growable: false);
    final mentionRanges = runs
        .where((run) => run.mention && run.mentionUserId != null)
        .map(
          (run) => _MessageMentionRange(
            start: run.start,
            end: run.end,
            userId: run.mentionUserId!,
          ),
        )
        .toList(growable: false);
    final inlineImages = _inlineImages
        .where((image) => image.offset < text.length)
        .toList(growable: false);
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
    return _MessageMarkup(
      text: text,
      runs: runs,
      quoteRanges: quoteRanges,
      codeBlockRanges: codeBlockRanges,
      linkRanges: linkRanges,
      mentionRanges: mentionRanges,
      inlineImages: inlineImages,
      spoilerRanges: List.unmodifiable(spoilerRanges),
      horizontalRules: List.unmodifiable(
        _horizontalRules.where((offset) => offset <= text.length),
      ),
      scriptSegments: List.unmodifiable(scriptSegments),
    );
  }

  void _handleTag(String rawTag) {
    final trimmed = rawTag.trim();
    if (trimmed.isEmpty || trimmed.startsWith('!')) {
      return;
    }

    final isClosing = trimmed.startsWith('/');
    final isSelfClosing = trimmed.endsWith('/');
    final body = isClosing
        ? trimmed.substring(1).trimLeft()
        : trimmed.substring(0, isSelfClosing ? trimmed.length - 1 : null);
    final tagName = _htmlTagName(body).toLowerCase();
    if (tagName.isEmpty) {
      return;
    }

    // `img` and `hr` are void elements: they must neither push nor pop a
    // style.
    if (tagName == 'img' || tagName == 'hr') {
      if (!isClosing) {
        tagName == 'img' ? _appendInlineImage(body) : _appendHorizontalRule();
      }
      return;
    }

    if (isClosing) {
      _closeTag(tagName);
      return;
    }

    _openTag(tagName, body);
    if (isSelfClosing && tagName != 'br') {
      _closeTag(tagName);
    }
  }

  void _openTag(String tagName, String rawBody) {
    switch (tagName) {
      case 'br':
        _appendNewline();
      case 'p' || 'div':
        _appendBlockBreak();
        _pushStyle(_style);
      case 'blockquote':
        _appendBlockBreak();
        _quoteStartStack.add(_buffer.length);
        _pushStyle(_style.copyWith(quote: true));
      case 'pre':
        _appendBlockBreak();
        _codeBlockStartStack.add(_buffer.length);
        _pushStyle(_style.copyWith(code: true, preserveWhitespace: true));
      case 'code':
        _pushStyle(_style.copyWith(code: true));
      case 'sup' || 'sub':
        // A script nested in another one stays part of the outer one, which
        // is rendered as a single raised or lowered piece.
        _pushStyle(
          _style.scriptIndex != null
              ? _style
              : _style.copyWith(
                  scriptIndex: _scriptCount++,
                  superscript: tagName == 'sup',
                ),
        );
      case 'b' || 'strong':
        _pushStyle(_style.copyWith(bold: true));
      case 'i' || 'em':
        _pushStyle(_style.copyWith(italic: true));
      case 'u' || 'ins':
        _pushStyle(_style.copyWith(underline: true));
      case 'del' || 's' || 'strike':
        _pushStyle(_style.copyWith(strike: true));
      case 'a':
        final href = _extractAttribute(rawBody, 'href');
        final mentionUserId = _mentionedUserId(href);
        if (mentionUserId != null) {
          _pushStyle(
            _style.copyWith(mention: true, mentionUserId: mentionUserId),
          );
        } else {
          _pushStyle(_style.copyWith(link: true, linkUrl: href));
        }
      case 'span' when _spoilerReason(rawBody) != null:
        final reason = _spoilerReason(rawBody)!;
        if (reason.isNotEmpty) {
          // Shown in front of the masked text, as Element does.
          _pushStyle(_style.copyWith(spoilerLabel: true));
          _appendDecodedText('($reason) ');
          _popStyle();
        }
        _pushStyle(_style.copyWith(spoilerIndex: _spoilerReasons.length));
        _spoilerReasons.add(reason);
      case 'font' || 'span':
        _pushStyle(
          _style.copyWith(
            color:
                _colorAttribute(rawBody, 'data-mx-color') ??
                (tagName == 'font' ? _colorAttribute(rawBody, 'color') : null),
            backgroundColor: _colorAttribute(rawBody, 'data-mx-bg-color'),
          ),
        );
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        _appendBlockBreak();
        _pushStyle(
          _style.copyWith(
            bold: true,
            headingLevel: int.tryParse(tagName.substring(1)),
          ),
        );
      case 'li':
        _appendListLineBreak();
        final depth = math.max(0, _listStack.length - 1);
        final indentation = List<String>.filled(depth, '  ').join();
        final marker = _listStack.isEmpty
            ? _unorderedListMarkers.first
            : _listStack.last.takeMarker(
                _unorderedListMarkers[depth % _unorderedListMarkers.length],
              );
        _buffer.write(indentation);
        _appendDecodedText('$marker ');
        _pushStyle(_style);
      case 'ul' || 'ol':
        if (_listStack.isEmpty) {
          _appendBlockBreak();
        } else {
          _appendListLineBreak();
        }
        final start = int.tryParse(_extractAttribute(rawBody, 'start') ?? '');
        _listStack.add(
          _MessageListContext(
            ordered: tagName == 'ol',
            nextIndex: tagName == 'ol' ? start ?? 1 : 1,
          ),
        );
        _pushStyle(_style);
      default:
        _pushStyle(_style);
    }
  }

  void _closeTag(String tagName) {
    switch (tagName) {
      case 'p' || 'div' || 'blockquote' || 'pre':
        if (tagName == 'blockquote') {
          _closeQuoteRange();
        } else if (tagName == 'pre') {
          _closeCodeBlockRange();
        }
        _popStyle();
        _appendBlockBreak();
      case 'li':
        _popStyle();
        _appendListLineBreak();
      case 'ul' || 'ol':
        _popStyle();
        if (_listStack.isNotEmpty) {
          _listStack.removeLast();
        }
        if (_listStack.isEmpty) {
          _appendBlockBreak();
        }
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        _popStyle();
        _appendBlockBreak();
      case 'br':
        _appendNewline();
      default:
        _popStyle();
    }
  }

  _MessageMarkupStyle get _style => _styleStack.last;

  void _pushStyle(_MessageMarkupStyle style) {
    _styleStack.add(style);
  }

  void _popStyle() {
    if (_styleStack.length > 1) {
      _styleStack.removeLast();
    }
  }

  /// Appends [rawText] as it appears in the HTML source, entities included.
  void _appendHtmlText(String rawText) {
    if (rawText.isEmpty) {
      return;
    }
    // Collapsing comes first so that `&nbsp;` keeps its space.
    _appendDecodedText(
      decodeHtmlEntities(
        _style.preserveWhitespace
            ? rawText
            : rawText.replaceAll(_collapsibleWhitespace, ' '),
      ),
    );
  }

  /// Appends [text] whose entities are already decoded, such as an attribute
  /// value, so that an escaped `&amp;#65;` stays `&#65;`.
  void _appendDecodedText(String decoded) {
    var text = decoded;
    // Whitespace at the start of a line is dropped like in a browser: the
    // source line break after a `<br />`, or between </p> and <p>, which
    // would also break the \n\n dedup in _appendBlockBreak.
    if (!_style.preserveWhitespace &&
        text.startsWith(' ') &&
        (_buffer.isEmpty || _buffer.toString().endsWith('\n'))) {
      text = text.substring(1);
    }
    if (text.isEmpty) {
      return;
    }

    final start = _buffer.length;
    _buffer.write(text);
    final end = _buffer.length;
    final style = _style;
    if (style.hasFormatting) {
      _runs.add(
        _MessageMarkupRun(
          start: start,
          end: end,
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
          spoilerIndex: style.spoilerIndex,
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
  void _appendInlineImage(String rawBody) {
    final src = _extractAttribute(rawBody, 'src');
    final alt =
        _extractAttribute(rawBody, 'alt') ??
        _extractAttribute(rawBody, 'title') ??
        '';
    if (src == null || !src.startsWith('mxc://')) {
      _appendDecodedText(alt);
      return;
    }

    _inlineImages.add(
      _MessageInlineImage(
        offset: _buffer.length,
        url: src,
        alt: alt,
        isEmoticon: _isEmoticonImage(rawBody, alt),
        spoilerIndex: _style.spoilerIndex,
      ),
    );
    _buffer.write(_MessageInlineImage.placeholder);
  }

  /// An `<hr>` takes an empty line of its own, on which the divider is
  /// painted; an empty line that already separates two blocks is reused
  /// unless it is the line of the previous `<hr>`.
  void _appendHorizontalRule() {
    final text = _buffer.toString();
    if (text.endsWith('\n\n') && text.length != _horizontalRuleEnd) {
      _horizontalRules.add(text.length - 1);
    } else {
      if (text.isNotEmpty && !text.endsWith('\n')) {
        _buffer.write('\n');
      }
      _horizontalRules.add(_buffer.length);
      _buffer.write('\n');
    }
    _horizontalRuleEnd = _buffer.length;
  }

  void _appendNewline() {
    if (_buffer.isEmpty || _buffer.toString().endsWith('\n')) {
      return;
    }
    _buffer.write('\n');
  }

  void _appendBlockBreak() {
    if (_buffer.isEmpty || _buffer.length == _horizontalRuleEnd) {
      return;
    }
    final text = _buffer.toString();
    if (text.endsWith('\n\n')) {
      return;
    }
    if (text.endsWith('\n')) {
      _buffer.write('\n');
    } else {
      _buffer.write('\n\n');
    }
  }

  void _appendListLineBreak() {
    if (_buffer.isEmpty || _buffer.toString().endsWith('\n')) {
      return;
    }
    _buffer.write('\n');
  }

  /// A `#rrggbb` or `#rgb` color attribute; Matrix allows nothing else.
  Color? _colorAttribute(String body, String attribute) {
    final value = _extractAttribute(body, attribute)?.trim();
    final hex = value == null ? null : _hexColor.firstMatch(value)?.group(1);
    if (hex == null) {
      return null;
    }
    final rgb = hex.length == 3
        ? hex.split('').map((digit) => '$digit$digit').join()
        : hex;
    return Color(0xFF000000 | int.parse(rgb, radix: 16));
  }

  String? _extractAttribute(String body, String attribute) {
    final pattern = RegExp(
      r'(?:^|\s)' + attribute + r'''\s*=\s*(?:"([^"]*)"|'([^']*)')''',
      caseSensitive: false,
    );
    final match = pattern.firstMatch(body);
    final value = match?.group(1) ?? match?.group(2);
    return value == null ? null : decodeHtmlEntities(value);
  }

  /// The SDK's HTML sanitizer drops `data-mx-emoticon`, so the `:shortcode:`
  /// alt or title that MSC2545 senders also write is accepted as the marker.
  bool _isEmoticonImage(String rawBody, String alt) {
    final shortcodePattern = RegExp(r'^:[^:\s]+:$');
    return _hasAttribute(rawBody, 'data-mx-emoticon') ||
        shortcodePattern.hasMatch(alt) ||
        shortcodePattern.hasMatch(_extractAttribute(rawBody, 'title') ?? '');
  }

  bool _hasAttribute(String body, String attribute) {
    return RegExp(
      r'(?:^|\s)' + RegExp.escape(attribute) + r'(?=[\s=/]|$)',
      caseSensitive: false,
    ).hasMatch(body);
  }

  static final RegExp _spoilerAttribute = RegExp(
    r'''(?:^|\s)data-mx-spoiler(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?''',
    caseSensitive: false,
  );

  /// The spoiler reason of a tag body, empty when the spoiler has none, or
  /// null when the tag is not a spoiler.
  String? _spoilerReason(String body) {
    final match = _spoilerAttribute.firstMatch(body);
    if (match == null) {
      return null;
    }
    final reason = match.group(1) ?? match.group(2) ?? match.group(3) ?? '';
    return decodeHtmlEntities(reason).trim();
  }

  String _trimTrailingNewlines(String text, {int minLength = 0}) {
    var end = text.length;
    while (end > minLength && text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    return text.substring(0, end);
  }

  void _closeQuoteRange() {
    if (_quoteStartStack.isEmpty) {
      return;
    }
    final start = _quoteStartStack.removeLast();
    var end = _buffer.length;
    final text = _buffer.toString();
    while (end > start && text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    if (start < end) {
      _quoteRanges.add(_MessageTextRange(start: start, end: end));
    }
  }

  void _closeCodeBlockRange() {
    if (_codeBlockStartStack.isEmpty) {
      return;
    }
    final start = _codeBlockStartStack.removeLast();
    var end = _buffer.length;
    final text = _buffer.toString();
    while (end > start && text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    if (start < end) {
      _codeBlockRanges.add(_MessageTextRange(start: start, end: end));
    }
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
  final int? spoilerIndex;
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
    this.spoilerIndex,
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
      spoilerIndex != null ||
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
    int? spoilerIndex,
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
      spoilerIndex: spoilerIndex ?? this.spoilerIndex,
      spoilerLabel: spoilerLabel ?? this.spoilerLabel,
      color: color ?? this.color,
      backgroundColor: backgroundColor ?? this.backgroundColor,
      scriptIndex: scriptIndex ?? this.scriptIndex,
      superscript: superscript ?? this.superscript,
    );
  }
}
