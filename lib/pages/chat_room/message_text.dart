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
  });

  @override
  Widget build(BuildContext context) {
    final html = formattedText;
    final document = html == null
        ? null
        : _MessageDocumentCache.instance.obtain(html);
    final content = document == null || !document.hasTables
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
          );

    if (!selectable || !_supportsInlineMessageSelection) {
      return content;
    }

    final selectionArea = SelectionArea(
      contextMenuBuilder: (_, _) => const SizedBox.shrink(),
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
    // Hidden spoiler text is still laid out (transparent) so revealing it
    // doesn't reflow the bubble; excluding the paragraph from selection
    // keeps it from being selected or copied meanwhile.
    final paragraph = hiddenSpoilers.isEmpty
        ? text
        : SelectionContainer.disabled(child: text);
    if (content.quoteRanges.isEmpty &&
        content.codeBlockRanges.isEmpty &&
        content.mentionRanges.isEmpty &&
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
              spoilers: hiddenSpoilers,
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
          TextSpan(text: text),
          trailingPlaceholder,
        ],
      );
    }

    final children = <InlineSpan>[];
    var cursor = 0;
    if (content.runs.isNotEmpty) {
      for (final run in content.runs) {
        _addTextWithInlineImages(children, content, cursor, run.start);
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
            backgroundColor: (style.color ?? Colors.black).withValues(
              alpha: 0.15,
            ),
          );
        }
        final spoilerIndex = run.spoilerIndex;
        if (spoilerIndex != null && !_revealedSpoilers.contains(spoilerIndex)) {
          final spoiler = content.spoilerRanges.firstWhere(
            (range) => range.index == spoilerIndex,
          );
          children.add(
            TextSpan(
              text: text.substring(run.start, run.end),
              style: _hiddenSpoilerStyle(runStyle),
              mouseCursor: SystemMouseCursors.click,
              recognizer: _spoilerRecognizer(spoilerIndex),
              semanticsLabel: spoilerLabels.add(spoilerIndex)
                  ? spoiler.semanticsLabel(context.l10n)
                  : '',
            ),
          );
          cursor = run.end;
          continue;
        }
        if (spoilerIndex != null) {
          runStyle = runStyle.copyWith(
            backgroundColor: (style.color ?? Colors.black).withValues(
              alpha: 0.1,
            ),
          );
        }
        children.add(
          TextSpan(
            text: text.substring(run.start, run.end),
            style: runStyle,
            mouseCursor: run.link || run.mention
                ? SystemMouseCursors.click
                : null,
            recognizer: run.link && run.linkUrl != null
                ? _linkRecognizer(run.linkUrl!)
                : run.mention && run.mentionUserId != null
                ? _mentionRecognizer(run.mentionUserId!)
                : null,
          ),
        );
        cursor = run.end;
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
      // The code block background spans its widest line, so a footer
      // reserved on its last line would be drawn over the code.
      if (content.endsWithCodeBlock) {
        children.add(const TextSpan(text: '\n'));
      }
      children.add(trailingPlaceholder);
    }
    return TextSpan(style: style, children: children);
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

  final String text;
  final List<_MessageMarkupRun> runs;
  final List<_MessageTextRange> quoteRanges;
  final List<_MessageTextRange> codeBlockRanges;
  final List<_MessageLinkRange> linkRanges;
  final List<_MessageMentionRange> mentionRanges;
  final List<_MessageInlineImage> inlineImages;
  final List<_MessageSpoilerRange> spoilerRanges;

  const _MessageParagraphContent({
    required this.text,
    required this.runs,
    required this.quoteRanges,
    required this.codeBlockRanges,
    required this.linkRanges,
    required this.mentionRanges,
    required this.inlineImages,
    required this.spoilerRanges,
  });

  static _MessageParagraphContent resolve({
    required String text,
    required String? formattedText,
  }) {
    final markup = formattedText == null
        ? null
        : _MessageMarkupCache.instance.obtain(formattedText);
    final canParsePlainTextQuotes =
        markup == null ||
        (markup.quoteRanges.isEmpty &&
            markup.runs.isEmpty &&
            markup.linkRanges.isEmpty &&
            markup.inlineImages.isEmpty);
    final plainTextQuoteMarkup = canParsePlainTextQuotes
        ? _PlainTextQuoteParser(markup?.text ?? text).parse()
        : null;
    final hasPlainTextQuotes =
        plainTextQuoteMarkup?.quoteRanges.isNotEmpty == true;
    final paragraphText = hasPlainTextQuotes
        ? plainTextQuoteMarkup!.text
        : markup?.text ?? plainTextQuoteMarkup!.text;
    final shouldDetectPlainTextLinks = markup == null || hasPlainTextQuotes;
    final linkRanges = shouldDetectPlainTextLinks
        ? _detectPlainTextLinks(paragraphText)
        : markup.linkRanges;
    final quoteRanges =
        (markup?.quoteRanges.isNotEmpty == true ? markup!.quoteRanges : null) ??
        plainTextQuoteMarkup?.quoteRanges ??
        const <_MessageTextRange>[];

    return _MessageParagraphContent(
      text: paragraphText,
      runs: markup?.runs ?? const <_MessageMarkupRun>[],
      quoteRanges: quoteRanges,
      codeBlockRanges: markup?.codeBlockRanges ?? const <_MessageTextRange>[],
      linkRanges: linkRanges,
      mentionRanges: markup?.mentionRanges ?? const <_MessageMentionRange>[],
      inlineImages: markup?.inlineImages ?? const <_MessageInlineImage>[],
      spoilerRanges: markup?.spoilerRanges ?? const <_MessageSpoilerRange>[],
    );
  }

  bool get endsWithCodeBlock =>
      codeBlockRanges.isNotEmpty && codeBlockRanges.last.end == text.length;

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
      TextSelection(baseOffset: start, extentOffset: end),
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
    fontStyle: run.italic || run.spoilerLabel
        ? FontStyle.italic
        : baseStyle.fontStyle,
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

  const _MessageDocumentView({
    required this.document,
    required this.style,
    required this.textAlign,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.spoilerScope,
  });

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    for (var index = 0; index < document.blocks.length; index++) {
      if (children.isNotEmpty) {
        children.add(const SizedBox(height: 8));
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

class _MessageDocument {
  final List<_MessageDocumentBlock> blocks;

  const _MessageDocument(this.blocks);

  bool get hasTables => blocks.any((block) => block.table != null);

  double get additionalEstimatedHeight {
    var height = 0.0;
    for (final block in blocks) {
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
      height += math.max(0, tableHeight - 20);
    }
    if (hasTables) {
      height += math.max(0, blocks.length - 1) * 8;
    }
    return height;
  }
}

class _MessageDocumentBlock {
  final String? html;
  final _MessageMarkup? markup;
  final _MessageTableData? table;

  const _MessageDocumentBlock.text({required this.html, required this.markup})
    : table = null;

  const _MessageDocumentBlock.table(this.table) : html = null, markup = null;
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

class _MessageDocumentParser {
  static final RegExp _tableStart = RegExp(
    r'<table(?:\s[^>]*)?>',
    caseSensitive: false,
  );
  static final RegExp _tableEnd = RegExp(r'</table\s*>', caseSensitive: false);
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

  const _MessageDocumentParser(this.html);

  _MessageDocument parse() {
    final blocks = <_MessageDocumentBlock>[];
    var cursor = 0;
    while (true) {
      final start = _tableStart.allMatches(html, cursor).firstOrNull;
      if (start == null) {
        _appendTextBlock(blocks, html.substring(cursor));
        break;
      }
      final end = _tableEnd.allMatches(html, start.end).firstOrNull;
      if (end == null) {
        _appendTextBlock(blocks, html.substring(cursor));
        break;
      }

      _appendTextBlock(blocks, html.substring(cursor, start.start));
      final tableHtml = html.substring(start.end, end.start);
      final table = _parseTable(tableHtml);
      if (table == null) {
        _appendTextBlock(blocks, html.substring(start.start, end.end));
      } else {
        blocks.add(_MessageDocumentBlock.table(table));
      }
      cursor = end.end;
    }

    if (blocks.isEmpty) {
      final markup = _MessageMarkupCache.instance.obtain(html);
      blocks.add(_MessageDocumentBlock.text(html: html, markup: markup));
    }
    return _MessageDocument(List.unmodifiable(blocks));
  }

  void _appendTextBlock(List<_MessageDocumentBlock> blocks, String fragment) {
    if (fragment.isEmpty) {
      return;
    }
    final markup = _MessageMarkupCache.instance.obtain(fragment);
    if (markup.text.trim().isEmpty) {
      return;
    }
    blocks.add(_MessageDocumentBlock.text(html: fragment, markup: markup));
  }

  _MessageTableData? _parseTable(String tableHtml) {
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
        final cellHtml = cellMatch.group(2)!;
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

  const _MessageMarkup({
    required this.text,
    required this.runs,
    required this.quoteRanges,
    required this.codeBlockRanges,
    required this.linkRanges,
    required this.mentionRanges,
    required this.inlineImages,
    required this.spoilerRanges,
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

class _MessageTextRange {
  final int start;
  final int end;

  const _MessageTextRange({required this.start, required this.end});
}

class _PlainTextQuoteMarkup {
  final String text;
  final List<_MessageTextRange> quoteRanges;

  const _PlainTextQuoteMarkup({required this.text, required this.quoteRanges});
}

class _PlainTextQuoteParser {
  final String text;

  const _PlainTextQuoteParser(this.text);

  _PlainTextQuoteMarkup parse() {
    final buffer = StringBuffer();
    final quoteRanges = <_MessageTextRange>[];
    var hasQuoteLine = false;
    int? quoteStart;
    var index = 0;

    void closeQuoteRange() {
      final start = quoteStart;
      if (start == null) {
        return;
      }
      var end = buffer.length;
      final parsedText = buffer.toString();
      while (end > start && parsedText.codeUnitAt(end - 1) == 0x0a) {
        end--;
      }
      if (start < end) {
        quoteRanges.add(_MessageTextRange(start: start, end: end));
      }
      quoteStart = null;
    }

    while (index < text.length) {
      final lineStart = index;
      while (index < text.length) {
        final codeUnit = text.codeUnitAt(index);
        if (codeUnit == 0x0a || codeUnit == 0x0d) {
          break;
        }
        index++;
      }

      final line = text.substring(lineStart, index);
      final quotePrefixLength = _quotePrefixLength(line);
      if (quotePrefixLength == null) {
        closeQuoteRange();
        buffer.write(line);
      } else {
        hasQuoteLine = true;
        quoteStart ??= buffer.length;
        buffer.write(line.substring(quotePrefixLength));
      }

      if (index < text.length) {
        final codeUnit = text.codeUnitAt(index);
        if (codeUnit == 0x0d &&
            index + 1 < text.length &&
            text.codeUnitAt(index + 1) == 0x0a) {
          index += 2;
        } else {
          index++;
        }
        buffer.write('\n');
      }
    }

    closeQuoteRange();
    if (!hasQuoteLine) {
      return _PlainTextQuoteMarkup(text: text, quoteRanges: const []);
    }

    return _PlainTextQuoteMarkup(
      text: buffer.toString(),
      quoteRanges: quoteRanges,
    );
  }

  int? _quotePrefixLength(String line) {
    var index = 0;
    var leadingSpaces = 0;
    while (index < line.length &&
        leadingSpaces < 3 &&
        line.codeUnitAt(index) == 0x20) {
      index++;
      leadingSpaces++;
    }
    if (index >= line.length || line.codeUnitAt(index) != 0x3e) {
      return null;
    }
    index++;
    if (index < line.length && line.codeUnitAt(index) == 0x20) {
      index++;
    }
    return index;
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
  double? trailingInset,
}) {
  return _MessageText(
    text: text,
    formattedText: formattedText,
    style: style,
    linkColor: linkColor,
    spoilerScope: spoilerScope,
    trailingInset: trailingInset,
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

class _MessageHtmlParser {
  static const List<String> _unorderedListMarkers = ['•', '◦', '▪'];

  /// Elements whose text is code or metadata rather than message content.
  /// Their content ends at the first matching end tag, as in HTML.
  static const Set<String> _rawTextElements = {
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
  static const Set<String> _droppedElements = {'mx-reply', 'template'};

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
        final droppedEnd = _endOfDroppedElement(rawTag, index);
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

    final text = _trimTrailingNewlines(_buffer.toString());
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
    return _MessageMarkup(
      text: text,
      runs: runs,
      quoteRanges: quoteRanges,
      codeBlockRanges: codeBlockRanges,
      linkRanges: linkRanges,
      mentionRanges: mentionRanges,
      inlineImages: inlineImages,
      spoilerRanges: List.unmodifiable(spoilerRanges),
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
    final tagName = _tagName(body).toLowerCase();
    if (tagName.isEmpty) {
      return;
    }

    // `img` is a void element: it must neither push nor pop a style.
    if (tagName == 'img') {
      if (!isClosing) {
        _appendInlineImage(body);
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
  void _appendDecodedText(String text) {
    if (text.isEmpty) {
      return;
    }
    // Drop inter-block whitespace (e.g. newlines between </p> and <p> in the
    // HTML source) so it does not break the \n\n dedup in _appendBlockBreak.
    if (!_style.preserveWhitespace &&
        text == ' ' &&
        (_buffer.isEmpty || _buffer.toString().endsWith('\n'))) {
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

  void _appendNewline() {
    if (_buffer.isEmpty || _buffer.toString().endsWith('\n')) {
      return;
    }
    _buffer.write('\n');
  }

  void _appendBlockBreak() {
    if (_buffer.isEmpty) {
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

  String _tagName(String body) {
    final match = RegExp(r'^[A-Za-z][A-Za-z0-9-]*').firstMatch(body);
    return match?.group(0) ?? '';
  }

  /// Where parsing resumes when the tag opened by [rawTag] starts an element
  /// that is dropped with its content, or null for any other tag.
  int? _endOfDroppedElement(String rawTag, int contentStart) {
    final trimmed = rawTag.trim();
    if (trimmed.startsWith('/') || trimmed.startsWith('!')) {
      return null;
    }
    final tagName = _tagName(trimmed).toLowerCase();
    final isRawText = _rawTextElements.contains(tagName);
    if (!isRawText && !_droppedElements.contains(tagName)) {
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

  String _trimTrailingNewlines(String text) {
    var end = text.length;
    while (end > 0 && text.codeUnitAt(end - 1) == 0x0a) {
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
      backgroundColor != null;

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
    );
  }
}
