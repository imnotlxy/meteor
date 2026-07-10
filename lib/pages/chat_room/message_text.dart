part of 'chat_room_page.dart';

/// Renders Matrix formatted text, including horizontally scrollable tables.
class _CachedMessageText extends StatelessWidget {
  final String cacheId;
  final String text;
  final String? formattedText;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final bool selectable;

  const _CachedMessageText({
    required this.cacheId,
    required this.text,
    this.formattedText,
    required this.style,
    this.textAlign = TextAlign.start,
    this.onMentionTap,
    this.mentionColor,
    this.selectable = false,
  });

  @override
  Widget build(BuildContext context) {
    if (selectable && _supportsInlineMessageSelection) {
      return _DesktopSelectableMessageText(
        text: text,
        formattedText: formattedText,
        style: style,
        textAlign: textAlign,
        onMentionTap: onMentionTap,
        mentionColor: mentionColor,
      );
    }

    final html = formattedText;
    final document = html == null
        ? null
        : _MessageDocumentCache.instance.obtain(html);
    if (document == null || !document.hasTables) {
      return _CachedMessageParagraph(
        cacheId: cacheId,
        text: text,
        formattedText: formattedText,
        style: style,
        textAlign: textAlign,
        onMentionTap: onMentionTap,
        mentionColor: mentionColor,
      );
    }

    return _MessageDocumentView(
      cacheId: cacheId,
      document: document,
      style: style,
      textAlign: textAlign,
      onMentionTap: onMentionTap,
      mentionColor: mentionColor,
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

/// Enables native drag selection on desktop while leaving right-click handling
/// to the message bubble's existing action menu.
class _DesktopSelectableMessageText extends StatefulWidget {
  final String text;
  final String? formattedText;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;

  const _DesktopSelectableMessageText({
    required this.text,
    required this.formattedText,
    required this.style,
    required this.textAlign,
    required this.onMentionTap,
    required this.mentionColor,
  });

  @override
  State<_DesktopSelectableMessageText> createState() =>
      _DesktopSelectableMessageTextState();
}

class _DesktopSelectableMessageTextState
    extends State<_DesktopSelectableMessageText> {
  final List<TapGestureRecognizer> _recognizers = [];
  late TextSpan _span;

  @override
  void initState() {
    super.initState();
    _span = _buildSpan();
  }

  @override
  void didUpdateWidget(covariant _DesktopSelectableMessageText oldWidget) {
    super.didUpdateWidget(oldWidget);
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
    _span = _buildSpan();
  }

  @override
  void dispose() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final selectionArea = SelectionArea(
      contextMenuBuilder: (_, _) => const SizedBox.shrink(),
      child: Text.rich(_span, textAlign: widget.textAlign),
    );
    final textColor = widget.style.color;
    if (textColor == null) {
      return selectionArea;
    }

    return TextSelectionTheme(
      data: TextSelectionTheme.of(
        context,
      ).copyWith(selectionColor: textColor.withValues(alpha: 0.28)),
      child: selectionArea,
    );
  }

  TextSpan _buildSpan() {
    final html = widget.formattedText;
    final markup = html == null
        ? null
        : _MessageMarkupCache.instance.obtain(html);
    if (markup != null && markup.runs.isNotEmpty) {
      return _spanForMarkup(markup);
    }

    final plainText = markup?.text ?? widget.text;
    final links = _MessageParagraphCache.instance._detectPlainTextLinks(
      plainText,
    );
    if (links.isEmpty) {
      return TextSpan(text: plainText, style: widget.style);
    }

    final children = <InlineSpan>[];
    var cursor = 0;
    for (final link in links) {
      if (link.start > cursor) {
        children.add(TextSpan(text: plainText.substring(cursor, link.start)));
      }
      children.add(
        TextSpan(
          text: plainText.substring(link.start, link.end),
          style: const TextStyle(decoration: TextDecoration.underline),
          mouseCursor: SystemMouseCursors.click,
          recognizer: _linkRecognizer(link.url),
        ),
      );
      cursor = link.end;
    }
    if (cursor < plainText.length) {
      children.add(TextSpan(text: plainText.substring(cursor)));
    }
    return TextSpan(style: widget.style, children: children);
  }

  TextSpan _spanForMarkup(_MessageMarkup markup) {
    final children = <InlineSpan>[];
    var cursor = 0;
    for (final run in markup.runs) {
      if (run.start > cursor) {
        children.add(TextSpan(text: markup.text.substring(cursor, run.start)));
      }
      var runStyle = _MessageParagraphCache.instance._styleForMarkupRun(
        widget.style,
        run,
      );
      if (run.code) {
        runStyle = runStyle.copyWith(
          backgroundColor: (widget.style.color ?? Colors.black).withValues(
            alpha: 0.15,
          ),
        );
      } else if (run.mention) {
        runStyle = runStyle.copyWith(backgroundColor: widget.mentionColor);
      }
      children.add(
        TextSpan(
          text: markup.text.substring(run.start, run.end),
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
    if (cursor < markup.text.length) {
      children.add(TextSpan(text: markup.text.substring(cursor)));
    }
    return TextSpan(style: widget.style, children: children);
  }

  TapGestureRecognizer _linkRecognizer(String url) {
    final recognizer = TapGestureRecognizer()
      ..onTap = () {
        final launchableUrl = _messageLaunchableUrl(url);
        if (launchableUrl != null) {
          launchUrl(
            Uri.parse(launchableUrl),
            mode: LaunchMode.externalApplication,
          );
        }
      };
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

class _CachedMessageParagraph extends LeafRenderObjectWidget {
  final String cacheId;
  final String text;
  final String? formattedText;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;

  const _CachedMessageParagraph({
    required this.cacheId,
    required this.text,
    this.formattedText,
    required this.style,
    this.textAlign = TextAlign.start,
    this.onMentionTap,
    this.mentionColor,
  });

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderCachedMessageText(
      cacheId: cacheId,
      text: text,
      formattedText: formattedText,
      style: style,
      textAlign: textAlign,
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      textDirection: Directionality.of(context),
      onMentionTap: onMentionTap,
      mentionColor: mentionColor,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCachedMessageText renderObject,
  ) {
    renderObject
      ..cacheId = cacheId
      ..text = text
      ..formattedText = formattedText
      ..style = style
      ..textAlign = textAlign
      ..textScaler = MediaQuery.textScalerOf(context)
      ..locale = Localizations.maybeLocaleOf(context)
      ..textDirection = Directionality.of(context)
      ..onMentionTap = onMentionTap
      ..mentionColor = mentionColor;
  }
}

class _RenderCachedMessageText extends RenderBox
    implements MouseTrackerAnnotation {
  String _cacheId;
  String _text;
  String? _formattedText;
  TextStyle _style;
  TextAlign _textAlign;
  TextScaler _textScaler;
  Locale? _locale;
  TextDirection _textDirection;
  ValueChanged<String>? _onMentionTap;
  Color? _mentionColor;
  _MessageParagraphLayout? _layout;
  TapGestureRecognizer? _tapRecognizer;

  _RenderCachedMessageText({
    required this._cacheId,
    required this._text,
    required this._formattedText,
    required this._style,
    required this._textAlign,
    required this._textScaler,
    required this._locale,
    required this._textDirection,
    this._onMentionTap,
    this._mentionColor,
  });

  set cacheId(String value) {
    if (_cacheId == value) {
      return;
    }
    _cacheId = value;
    _clearLayout();
    markNeedsLayout();
  }

  set text(String value) {
    if (_text == value) {
      return;
    }
    _text = value;
    _clearLayout();
    markNeedsLayout();
    markNeedsSemanticsUpdate();
  }

  set formattedText(String? value) {
    if (_formattedText == value) {
      return;
    }
    _formattedText = value;
    _clearLayout();
    markNeedsLayout();
  }

  set style(TextStyle value) {
    if (_style == value) {
      return;
    }
    _style = value;
    _clearLayout();
    markNeedsLayout();
  }

  set textAlign(TextAlign value) {
    if (_textAlign == value) {
      return;
    }
    _textAlign = value;
    _clearLayout();
    markNeedsLayout();
  }

  set textScaler(TextScaler value) {
    if (_textScaler == value) {
      return;
    }
    _textScaler = value;
    _clearLayout();
    markNeedsLayout();
  }

  set locale(Locale? value) {
    if (_locale == value) {
      return;
    }
    _locale = value;
    _clearLayout();
    markNeedsLayout();
  }

  set textDirection(TextDirection value) {
    if (_textDirection == value) {
      return;
    }
    _textDirection = value;
    _clearLayout();
    markNeedsLayout();
    markNeedsSemanticsUpdate();
  }

  set onMentionTap(ValueChanged<String>? value) {
    _onMentionTap = value;
  }

  set mentionColor(Color? value) {
    if (_mentionColor == value) {
      return;
    }
    _mentionColor = value;
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    if (_layout == null) {
      markNeedsLayout();
    }
  }

  @override
  void detach() {
    _clearLayout();
    super.detach();
  }

  @override
  void dispose() {
    _tapRecognizer?.dispose();
    _tapRecognizer = null;
    super.dispose();
  }

  @override
  void performLayout() {
    final layoutWidth = constraints.maxWidth.isFinite
        ? constraints.maxWidth
        : constraints.biggest.width;
    final constrainedWidth = layoutWidth.isFinite
        ? layoutWidth.clamp(0.0, double.infinity).toDouble()
        : 0.0;
    final layout = _MessageParagraphCache.instance.obtain(
      cacheId: _cacheId,
      text: _text,
      formattedText: _formattedText,
      style: _style,
      textScaler: _textScaler,
      locale: _locale,
      textDirection: _textDirection,
      textAlign: _textAlign,
      maxWidth: constrainedWidth,
    );
    _setLayout(layout);
    size = constraints.constrain(_layout!.size);
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    return _layoutForIntrinsic(double.infinity).paragraph.minIntrinsicWidth;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    return _layoutForIntrinsic(double.infinity).paragraph.maxIntrinsicWidth;
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    return _layoutForIntrinsic(width).height;
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    return _layoutForIntrinsic(width).height;
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) {
    final layout = _layout;
    if (layout == null) {
      return null;
    }
    return switch (baseline) {
      TextBaseline.alphabetic =>
        layout.paragraph.alphabeticBaseline + layout.paragraphOffset.dy,
      TextBaseline.ideographic =>
        layout.paragraph.ideographicBaseline + layout.paragraphOffset.dy,
    };
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final layout = _layout;
    if (layout == null) {
      return;
    }
    layout.paintDecorations(context.canvas, offset, _style, _mentionColor);
    context.canvas.drawParagraph(
      layout.paragraph,
      offset + layout.paragraphOffset,
    );
  }

  @override
  bool hitTestSelf(Offset position) {
    final layout = _layout;
    if (layout == null) return false;
    if (layout.linkRanges.isNotEmpty && layout.linkUrlAt(position) != null) {
      return true;
    }
    if (layout.mentionRanges.isNotEmpty &&
        layout.mentionUserIdAt(position) != null) {
      return true;
    }
    return false;
  }

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    assert(debugHandleEvent(event, entry));
    if (event is PointerDownEvent) {
      final layout = _layout;
      if (layout == null) return;
      final url = layout.linkUrlAt(event.localPosition);
      final mentionUserId = layout.mentionUserIdAt(event.localPosition);
      if (url == null && mentionUserId == null) return;
      _tapRecognizer?.dispose();
      final recognizer = TapGestureRecognizer()
        ..onTapUp = (_) {
          if (url != null) {
            _launchUrl(url);
          } else if (mentionUserId != null) {
            _onMentionTap?.call(mentionUserId);
          }
        };
      recognizer.addPointer(event);
      _tapRecognizer = recognizer;
    }
  }

  void _launchUrl(String url) {
    final launchableUrl = _messageLaunchableUrl(url);
    if (launchableUrl == null) return;
    launchUrl(Uri.parse(launchableUrl), mode: LaunchMode.externalApplication);
  }

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    config
      ..label = _text
      ..textDirection = _textDirection;
  }

  // -- MouseTrackerAnnotation --

  @override
  MouseCursor get cursor => SystemMouseCursors.click;

  @override
  PointerEnterEventListener? get onEnter => null;

  @override
  PointerExitEventListener? get onExit => null;

  @override
  bool get validForMouseTracker => true;

  _MessageParagraphLayout _layoutForIntrinsic(double maxWidth) {
    final width = maxWidth.isFinite
        ? maxWidth.clamp(0.0, double.infinity).toDouble()
        : double.infinity;
    return _MessageParagraphCache.instance.obtain(
      cacheId: _cacheId,
      text: _text,
      formattedText: _formattedText,
      style: _style,
      textScaler: _textScaler,
      locale: _locale,
      textDirection: _textDirection,
      textAlign: _textAlign,
      maxWidth: width,
    );
  }

  void _setLayout(_MessageParagraphLayout layout) {
    if (identical(_layout, layout)) {
      return;
    }
    _clearLayout();
    _layout = layout..retain();
  }

  void _clearLayout() {
    final layout = _layout;
    if (layout == null) {
      return;
    }
    _layout = null;
    layout.release();
  }
}

class _MessageParagraphLayout {
  static const double quoteInset = 14;
  static const double quoteStrokeWidth = 3;
  static const double codeBlockInset = 6;
  static const double codeBlockVerticalInset = 4;

  final ui.Paragraph paragraph;
  final Size size;
  final Offset paragraphOffset;
  final List<_MessageTextRange> quoteRanges;
  final List<_MessageTextRange> codeBlockRanges;
  final List<_MessageLinkRange> linkRanges;
  final List<_MessageMentionRange> mentionRanges;
  int _activeCount = 0;
  bool _isDisposed = false;

  _MessageParagraphLayout({
    required this.paragraph,
    required this.size,
    this.paragraphOffset = Offset.zero,
    this.quoteRanges = const [],
    this.codeBlockRanges = const [],
    this.linkRanges = const [],
    this.mentionRanges = const [],
  });

  String? linkUrlAt(Offset localOffset) {
    if (linkRanges.isEmpty) return null;
    final textOffset = localOffset - paragraphOffset;
    final position = paragraph.getPositionForOffset(textOffset);
    final charIndex = position.offset;
    for (final range in linkRanges) {
      if (charIndex >= range.start && charIndex < range.end) {
        return range.url;
      }
    }
    return null;
  }

  String? mentionUserIdAt(Offset localOffset) {
    if (mentionRanges.isEmpty) return null;
    final textOffset = localOffset - paragraphOffset;
    final position = paragraph.getPositionForOffset(textOffset);
    final charIndex = position.offset;
    for (final range in mentionRanges) {
      if (charIndex >= range.start && charIndex < range.end) {
        return range.userId;
      }
    }
    return null;
  }

  double get height => size.height;

  bool get isActive => _activeCount > 0;

  void retain() {
    assert(!_isDisposed);
    _activeCount++;
  }

  void release() {
    assert(_activeCount > 0);
    _activeCount--;
    _MessageParagraphCache.instance.evictOverflow();
  }

  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    paragraph.dispose();
  }

  void paintDecorations(
    Canvas canvas,
    Offset offset,
    TextStyle style, [
    Color? mentionColor,
  ]) {
    if (codeBlockRanges.isNotEmpty) {
      const verticalPadding = codeBlockVerticalInset;
      const horizontalPadding = codeBlockInset;
      final bgColor = (style.color ?? const Color(0xFF000000)).withValues(
        alpha: 0.15,
      );
      for (final range in codeBlockRanges) {
        final boxes = paragraph.getBoxesForRange(range.start, range.end);
        if (boxes.isEmpty) {
          continue;
        }
        final left =
            boxes
                .map((box) => box.left)
                .reduce((current, next) => current < next ? current : next) +
            offset.dx +
            paragraphOffset.dx -
            horizontalPadding;
        final top =
            boxes
                .map((box) => box.top)
                .reduce((current, next) => current < next ? current : next) +
            offset.dy +
            paragraphOffset.dy -
            verticalPadding;
        final right =
            boxes
                .map((box) => box.right)
                .reduce((current, next) => current > next ? current : next) +
            offset.dx +
            paragraphOffset.dx +
            horizontalPadding;
        final bottom =
            boxes
                .map((box) => box.bottom)
                .reduce((current, next) => current > next ? current : next) +
            offset.dy +
            paragraphOffset.dy +
            verticalPadding;
        if (right <= left || bottom <= top) {
          continue;
        }
        final rect = RRect.fromLTRBR(
          left,
          top,
          right,
          bottom,
          const Radius.circular(6),
        );
        canvas.drawRRect(rect, Paint()..color = bgColor);
      }
    }

    if (mentionRanges.isNotEmpty) {
      const mentionVerticalPadding = 3.0;
      const mentionHorizontalPadding = 5.0;
      final pillColor =
          mentionColor ??
          (style.color ?? const Color(0xFF000000)).withValues(alpha: 0.18);
      for (final range in mentionRanges) {
        final boxes = paragraph.getBoxesForRange(range.start, range.end);
        for (final box in boxes) {
          final left =
              box.left +
              offset.dx +
              paragraphOffset.dx -
              mentionHorizontalPadding;
          final top =
              box.top + offset.dy + paragraphOffset.dy - mentionVerticalPadding;
          final right =
              box.right +
              offset.dx +
              paragraphOffset.dx +
              mentionHorizontalPadding;
          final bottom =
              box.bottom +
              offset.dy +
              paragraphOffset.dy +
              mentionVerticalPadding;
          final rect = RRect.fromLTRBR(
            left,
            top,
            right,
            bottom,
            Radius.circular((bottom - top) / 2),
          );
          canvas.drawRRect(rect, Paint()..color = pillColor);
        }
      }
    }

    if (quoteRanges.isEmpty) {
      return;
    }

    final paint = Paint()
      ..color = (style.color ?? Colors.black).withValues(alpha: 0.45)
      ..strokeWidth = quoteStrokeWidth
      ..strokeCap = StrokeCap.round;
    final lineX = offset.dx + quoteStrokeWidth / 2;
    for (final range in quoteRanges) {
      final boxes = paragraph.getBoxesForRange(range.start, range.end);
      if (boxes.isEmpty) {
        continue;
      }
      final top =
          boxes
              .map((box) => box.top)
              .reduce((current, next) => current < next ? current : next) +
          offset.dy +
          paragraphOffset.dy +
          1;
      final bottom =
          boxes
              .map((box) => box.bottom)
              .reduce((current, next) => current > next ? current : next) +
          offset.dy +
          paragraphOffset.dy -
          1;
      if (bottom <= top) {
        continue;
      }
      canvas.drawLine(Offset(lineX, top), Offset(lineX, bottom), paint);
    }
  }
}

class _MessageParagraphCache {
  static const int _maxEntries = 1024;
  static final _MessageParagraphCache instance = _MessageParagraphCache._();

  final LinkedHashMap<_MessageParagraphKey, _MessageParagraphLayout> _layouts =
      LinkedHashMap<_MessageParagraphKey, _MessageParagraphLayout>();

  _MessageParagraphCache._();

  _MessageParagraphLayout obtain({
    required String cacheId,
    required String text,
    String? formattedText,
    required TextStyle style,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required double maxWidth,
  }) {
    final key = _key(
      cacheId: cacheId,
      text: text,
      formattedText: formattedText,
      style: style,
      textScaler: textScaler,
      locale: locale,
      textDirection: textDirection,
      textAlign: textAlign,
      maxWidth: maxWidth,
    );
    final cached = _layouts.remove(key);
    if (cached != null) {
      _layouts[key] = cached;
      return cached;
    }

    final layout = _buildLayout(
      text: text,
      formattedText: formattedText,
      style: style,
      textScaler: textScaler,
      locale: locale,
      textDirection: textDirection,
      textAlign: textAlign,
      maxWidth: maxWidth,
    );
    _layouts[key] = layout;
    evictOverflow();
    return layout;
  }

  bool contains({
    required String cacheId,
    required String text,
    String? formattedText,
    required TextStyle style,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required double maxWidth,
  }) {
    return _layouts.containsKey(
      _key(
        cacheId: cacheId,
        text: text,
        formattedText: formattedText,
        style: style,
        textScaler: textScaler,
        locale: locale,
        textDirection: textDirection,
        textAlign: textAlign,
        maxWidth: maxWidth,
      ),
    );
  }

  _MessageParagraphKey _key({
    required String cacheId,
    required String text,
    String? formattedText,
    required TextStyle style,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required double maxWidth,
  }) {
    return _MessageParagraphKey(
      cacheId: cacheId,
      text: text,
      formattedText: formattedText,
      style: style,
      textScaler: textScaler,
      locale: locale,
      textDirection: textDirection,
      textAlign: textAlign,
      widthBucket: _widthBucket(maxWidth),
    );
  }

  int _widthBucket(double width) {
    if (!width.isFinite) {
      return -1;
    }
    return (width * 10).round();
  }

  _MessageParagraphLayout _buildLayout({
    required String text,
    String? formattedText,
    required TextStyle style,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required double maxWidth,
  }) {
    final effectiveMaxWidth = maxWidth.isFinite
        ? maxWidth.clamp(0.0, double.infinity).toDouble()
        : double.infinity;
    final paragraphStyle = style.getParagraphStyle(
      textAlign: textAlign,
      textDirection: textDirection,
      textScaler: textScaler,
      locale: locale,
    );
    final markup = formattedText == null
        ? null
        : _MessageMarkupCache.instance.obtain(formattedText);
    final canParsePlainTextQuotes =
        markup == null ||
        (markup.quoteRanges.isEmpty &&
            markup.runs.isEmpty &&
            markup.linkRanges.isEmpty);
    final plainTextQuoteMarkup = canParsePlainTextQuotes
        ? _PlainTextQuoteParser(markup?.text ?? text).parse()
        : null;
    final hasPlainTextQuotes =
        plainTextQuoteMarkup?.quoteRanges.isNotEmpty == true;
    final paragraphText = hasPlainTextQuotes
        ? plainTextQuoteMarkup!.text
        : markup?.text ?? plainTextQuoteMarkup!.text;
    final shouldDetectPlainTextLinks = markup == null || hasPlainTextQuotes;
    final plainTextLinks = shouldDetectPlainTextLinks
        ? _detectPlainTextLinks(paragraphText)
        : const <_MessageLinkRange>[];
    final quoteRanges =
        (markup?.quoteRanges.isNotEmpty == true ? markup!.quoteRanges : null) ??
        plainTextQuoteMarkup?.quoteRanges ??
        const <_MessageTextRange>[];
    final codeBlockRanges =
        markup?.codeBlockRanges ?? const <_MessageTextRange>[];
    final hasCodeBlocks = codeBlockRanges.isNotEmpty;
    final quoteInset = quoteRanges.isNotEmpty
        ? _MessageParagraphLayout.quoteInset
        : 0.0;
    final codeInset = hasCodeBlocks
        ? _MessageParagraphLayout.codeBlockInset
        : 0.0;
    final codeVerticalInset = hasCodeBlocks
        ? _MessageParagraphLayout.codeBlockVerticalInset
        : 0.0;
    final leftInset = quoteInset + codeInset;
    final paragraphMaxWidth = effectiveMaxWidth.isFinite
        ? (effectiveMaxWidth - leftInset - codeInset)
              .clamp(0.0, double.infinity)
              .toDouble()
        : effectiveMaxWidth;
    final builder = ui.ParagraphBuilder(paragraphStyle);
    if (markup != null && markup.runs.isNotEmpty) {
      var cursor = 0;
      for (final run in markup.runs) {
        if (run.start > cursor) {
          builder
            ..pushStyle(style.getTextStyle(textScaler: textScaler))
            ..addText(paragraphText.substring(cursor, run.start))
            ..pop();
        }
        builder
          ..pushStyle(
            _styleForMarkupRun(style, run).getTextStyle(textScaler: textScaler),
          )
          ..addText(paragraphText.substring(run.start, run.end))
          ..pop();
        cursor = run.end;
      }
      if (cursor < paragraphText.length) {
        builder
          ..pushStyle(style.getTextStyle(textScaler: textScaler))
          ..addText(paragraphText.substring(cursor));
      }
    } else if (plainTextLinks.isNotEmpty) {
      final linkStyle = style.copyWith(decoration: TextDecoration.underline);
      var cursor = 0;
      for (final link in plainTextLinks) {
        if (link.start > cursor) {
          builder
            ..pushStyle(style.getTextStyle(textScaler: textScaler))
            ..addText(paragraphText.substring(cursor, link.start))
            ..pop();
        }
        builder
          ..pushStyle(linkStyle.getTextStyle(textScaler: textScaler))
          ..addText(paragraphText.substring(link.start, link.end))
          ..pop();
        cursor = link.end;
      }
      if (cursor < paragraphText.length) {
        builder
          ..pushStyle(style.getTextStyle(textScaler: textScaler))
          ..addText(paragraphText.substring(cursor));
      }
    } else {
      builder
        ..pushStyle(style.getTextStyle(textScaler: textScaler))
        ..addText(paragraphText);
    }
    final paragraph = builder.build()
      ..layout(ui.ParagraphConstraints(width: paragraphMaxWidth));
    final paragraphWidth =
        _usesFullParagraphWidth(textAlign) && paragraphMaxWidth.isFinite
        ? paragraphMaxWidth
        : paragraphMaxWidth.isFinite
        ? paragraph.maxIntrinsicWidth.clamp(0.0, paragraphMaxWidth).toDouble()
        : paragraph.maxIntrinsicWidth;
    final width = paragraphWidth + leftInset + codeInset;
    final height = paragraph.height + 2 * codeVerticalInset;
    final linkRanges = shouldDetectPlainTextLinks
        ? plainTextLinks
        : markup.linkRanges;
    final mentionRanges =
        markup?.mentionRanges ?? const <_MessageMentionRange>[];
    return _MessageParagraphLayout(
      paragraph: paragraph,
      size: Size(width, height),
      paragraphOffset: Offset(leftInset, codeVerticalInset),
      quoteRanges: quoteRanges,
      codeBlockRanges: codeBlockRanges,
      linkRanges: linkRanges,
      mentionRanges: mentionRanges,
    );
  }

  static final RegExp _urlPattern = RegExp(
    r'https?://[^\s<>"\)\]]+',
    caseSensitive: false,
  );

  List<_MessageLinkRange> _detectPlainTextLinks(String text) {
    final matches = _urlPattern.allMatches(text);
    if (matches.isEmpty) return const [];
    return matches
        .map(
          (m) => _MessageLinkRange(
            start: m.start,
            end: m.end,
            url: text.substring(m.start, m.end),
          ),
        )
        .toList(growable: false);
  }

  TextStyle _styleForMarkupRun(TextStyle baseStyle, _MessageMarkupRun run) {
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
      if (run.link) TextDecoration.underline,
    ];

    return baseStyle.copyWith(
      fontFamily: run.code ? 'monospace' : baseStyle.fontFamily,
      fontSize: baseFontSize * headingScale * (run.code ? 0.95 : 1.0),
      fontWeight: run.bold || run.headingLevel != null || run.mention
          ? FontWeight.w700
          : baseStyle.fontWeight,
      fontStyle: run.italic ? FontStyle.italic : baseStyle.fontStyle,
      decoration: decoration.isEmpty
          ? baseStyle.decoration
          : TextDecoration.combine(decoration),
      height: run.headingLevel != null ? 1.2 : baseStyle.height,
    );
  }

  bool _usesFullParagraphWidth(TextAlign textAlign) {
    return switch (textAlign) {
      TextAlign.left ||
      TextAlign.right ||
      TextAlign.center ||
      TextAlign.justify => true,
      TextAlign.start || TextAlign.end => false,
    };
  }

  void evictOverflow() {
    if (_layouts.length <= _maxEntries) {
      return;
    }
    for (final key in List<_MessageParagraphKey>.of(_layouts.keys)) {
      if (_layouts.length <= _maxEntries) {
        return;
      }
      final layout = _layouts[key];
      if (layout == null || layout.isActive) {
        continue;
      }
      _layouts.remove(key);
      layout.dispose();
    }
  }
}

class _MessageParagraphKey {
  final String cacheId;
  final String text;
  final String? formattedText;
  final TextStyle style;
  final TextScaler textScaler;
  final Locale? locale;
  final TextDirection textDirection;
  final TextAlign textAlign;
  final int widthBucket;

  const _MessageParagraphKey({
    required this.cacheId,
    required this.text,
    required this.formattedText,
    required this.style,
    required this.textScaler,
    required this.locale,
    required this.textDirection,
    required this.textAlign,
    required this.widthBucket,
  });

  @override
  bool operator ==(Object other) {
    return other is _MessageParagraphKey &&
        cacheId == other.cacheId &&
        text == other.text &&
        formattedText == other.formattedText &&
        style == other.style &&
        textScaler == other.textScaler &&
        locale == other.locale &&
        textDirection == other.textDirection &&
        textAlign == other.textAlign &&
        widthBucket == other.widthBucket;
  }

  @override
  int get hashCode => Object.hash(
    cacheId,
    text,
    formattedText,
    style,
    textScaler,
    locale,
    textDirection,
    textAlign,
    widthBucket,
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

String? _messageLaunchableUrl(String? url) {
  final trimmedUrl = url?.trim();
  if (trimmedUrl == null || trimmedUrl.isEmpty) {
    return null;
  }

  final uri = Uri.tryParse(trimmedUrl);
  if (uri == null || uri.host.isEmpty) {
    return null;
  }

  final scheme = uri.scheme.toLowerCase();
  return switch (scheme) {
    'http' || 'https' => trimmedUrl,
    _ => null,
  };
}

String? _matrixToUserId(String? url) {
  if (url == null) return null;
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host != 'matrix.to') return null;
  var fragment = Uri.decodeComponent(uri.fragment);
  if (fragment.startsWith('/')) {
    fragment = fragment.substring(1);
  }
  if (!fragment.startsWith('@')) return null;
  return fragment;
}

class _MessageDocumentView extends StatelessWidget {
  final String cacheId;
  final _MessageDocument document;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;

  const _MessageDocumentView({
    required this.cacheId,
    required this.document,
    required this.style,
    required this.textAlign,
    this.onMentionTap,
    this.mentionColor,
  });

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    for (var index = 0; index < document.blocks.length; index++) {
      if (children.isNotEmpty) {
        children.add(const SizedBox(height: 8));
      }
      final block = document.blocks[index];
      if (block.table case final table?) {
        children.add(
          _MessageTable(
            cacheId: '$cacheId-table-$index',
            table: table,
            style: style,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
          ),
        );
      } else {
        final markup = block.markup!;
        children.add(
          _CachedMessageParagraph(
            cacheId: '$cacheId-block-$index',
            text: markup.text,
            formattedText: block.html,
            style: style,
            textAlign: textAlign,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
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

  final String cacheId;
  final _MessageTableData table;
  final TextStyle style;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;

  const _MessageTable({
    required this.cacheId,
    required this.table,
    required this.style,
    this.onMentionTap,
    this.mentionColor,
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
          label:
              'Table with ${table.rows.length} rows and '
              '${table.columnCount} columns',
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
    return _CachedMessageParagraph(
      cacheId: '$cacheId-$row-$column',
      text: cell.markup.text,
      formattedText: cell.html,
      style: cell.isHeader
          ? style.copyWith(fontWeight: FontWeight.w700)
          : style,
      onMentionTap: onMentionTap,
      mentionColor: mentionColor,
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

  const _MessageMarkup({
    required this.text,
    required this.runs,
    required this.quoteRanges,
    required this.codeBlockRanges,
    required this.linkRanges,
    required this.mentionRanges,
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
  final bool strike;
  final bool code;
  final bool link;
  final String? linkUrl;
  final bool mention;
  final String? mentionUserId;
  final bool quote;
  final int? headingLevel;

  const _MessageMarkupRun({
    required this.start,
    required this.end,
    required this.bold,
    required this.italic,
    required this.strike,
    required this.code,
    required this.link,
    this.linkUrl,
    required this.mention,
    this.mentionUserId,
    required this.quote,
    required this.headingLevel,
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
String parseMessageHtmlForTesting(String html) {
  return _MessageHtmlParser(html).parse().text;
}

class _MessageHtmlParser {
  static const List<String> _unorderedListMarkers = ['•', '◦', '▪'];

  final String html;
  final StringBuffer _buffer = StringBuffer();
  final List<_MessageMarkupRun> _runs = [];
  final List<_MessageTextRange> _quoteRanges = [];
  final List<_MessageTextRange> _codeBlockRanges = [];
  final List<_MessageMarkupStyle> _styleStack = [const _MessageMarkupStyle()];
  final List<int> _quoteStartStack = [];
  final List<int> _codeBlockStartStack = [];
  final List<_MessageListContext> _listStack = [];

  _MessageHtmlParser(this.html);

  _MessageMarkup parse() {
    var index = 0;
    while (index < html.length) {
      final char = html.codeUnitAt(index);
      if (char == 0x3c) {
        final tagEnd = html.indexOf('>', index + 1);
        if (tagEnd == -1) {
          _appendText(html.substring(index));
          break;
        }
        _handleTag(html.substring(index + 1, tagEnd));
        index = tagEnd + 1;
      } else {
        final nextTag = html.indexOf('<', index);
        final end = nextTag == -1 ? html.length : nextTag;
        _appendText(html.substring(index, end));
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
          final linkUrl = run.link ? _messageLaunchableUrl(run.linkUrl) : null;
          return _MessageMarkupRun(
            start: run.start,
            end: run.end.clamp(0, text.length).toInt(),
            bold: run.bold,
            italic: run.italic,
            strike: run.strike,
            code: run.code,
            link: linkUrl != null,
            linkUrl: linkUrl,
            mention: run.mention,
            mentionUserId: run.mentionUserId,
            quote: run.quote,
            headingLevel: run.headingLevel,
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
    return _MessageMarkup(
      text: text,
      runs: runs,
      quoteRanges: quoteRanges,
      codeBlockRanges: codeBlockRanges,
      linkRanges: linkRanges,
      mentionRanges: mentionRanges,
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
      case 'del' || 's' || 'strike':
        _pushStyle(_style.copyWith(strike: true));
      case 'a':
        final href = _extractAttribute(rawBody, 'href');
        final mentionUserId = _matrixToUserId(href);
        if (mentionUserId != null) {
          _pushStyle(
            _style.copyWith(mention: true, mentionUserId: mentionUserId),
          );
        } else {
          _pushStyle(_style.copyWith(link: true, linkUrl: href));
        }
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
        _appendText('$marker ');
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

  void _appendText(String rawText) {
    if (rawText.isEmpty) {
      return;
    }
    final text = _style.preserveWhitespace
        ? _decodeEntities(rawText)
        : _decodeEntities(rawText).replaceAll(RegExp(r'\s+'), ' ');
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
          strike: style.strike,
          code: style.code,
          link: style.link,
          linkUrl: style.linkUrl,
          mention: style.mention,
          mentionUserId: style.mentionUserId,
          quote: style.quote,
          headingLevel: style.headingLevel,
        ),
      );
    }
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
    final match = RegExp(r'^[A-Za-z][A-Za-z0-9]*').firstMatch(body);
    return match?.group(0) ?? '';
  }

  String _decodeEntities(String text) {
    return text
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&nbsp;', ' ');
  }

  String? _extractAttribute(String body, String attribute) {
    final pattern = RegExp(
      attribute + r'''\s*=\s*["']([^"']*)["']''',
      caseSensitive: false,
    );
    return pattern.firstMatch(body)?.group(1);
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
  final bool strike;
  final bool code;
  final bool link;
  final String? linkUrl;
  final bool mention;
  final String? mentionUserId;
  final bool quote;
  final bool preserveWhitespace;
  final int? headingLevel;

  const _MessageMarkupStyle({
    this.bold = false,
    this.italic = false,
    this.strike = false,
    this.code = false,
    this.link = false,
    this.linkUrl,
    this.mention = false,
    this.mentionUserId,
    this.quote = false,
    this.preserveWhitespace = false,
    this.headingLevel,
  });

  bool get hasFormatting =>
      bold ||
      italic ||
      strike ||
      code ||
      link ||
      mention ||
      quote ||
      headingLevel != null;

  _MessageMarkupStyle copyWith({
    bool? bold,
    bool? italic,
    bool? strike,
    bool? code,
    bool? link,
    String? linkUrl,
    bool? mention,
    String? mentionUserId,
    bool? quote,
    bool? preserveWhitespace,
    int? headingLevel,
  }) {
    return _MessageMarkupStyle(
      bold: bold ?? this.bold,
      italic: italic ?? this.italic,
      strike: strike ?? this.strike,
      code: code ?? this.code,
      link: link ?? this.link,
      linkUrl: linkUrl ?? this.linkUrl,
      mention: mention ?? this.mention,
      mentionUserId: mentionUserId ?? this.mentionUserId,
      quote: quote ?? this.quote,
      preserveWhitespace: preserveWhitespace ?? this.preserveWhitespace,
      headingLevel: headingLevel ?? this.headingLevel,
    );
  }
}
