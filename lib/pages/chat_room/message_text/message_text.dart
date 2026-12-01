/// The text of a message: its formatted body laid out with mentions, links,
/// spoilers, inline images, tables, quotes and details, and selectable.
library;

import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/message_list/history_viewport.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/models/message_document.dart';
import 'package:meteor/services/highlight/code_highlighter.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/theme/code_colors.dart';
import 'package:meteor/theme/content_colors.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/inline_code_background.dart';
import 'package:meteor/widgets/line_selection_highlight.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/mxc_image.dart';
import 'package:meteor/services/account_scope.dart';

part 'message_document.dart';
part 'message_document_data.dart';
part 'message_markup.dart';
part 'message_spoiler.dart';
part 'message_large_emoji.dart';
part 'message_links.dart';

/// Renders Matrix formatted text, including horizontally scrollable tables.
///
/// On desktop, [selectable] wraps the content in a [SelectionArea] so the user
/// can drag-select with the mouse; touch, like mobile, keeps the long-press
/// "Select text" sheet instead.
class MessageText extends StatelessWidget {
  final String text;

  /// The HTML of [text], which Rust reads and this lays out.
  final String? formattedText;

  /// What Rust read out of [formattedText] already, as it did for a
  /// timeline message.
  final MessageDocumentData? document;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final MentionColors? mentionColors;

  /// Foreground for links; defaults to the text color, which keeps links on
  /// tinted bubbles readable while the underline still marks them.
  final Color? linkColor;
  final bool selectable;

  /// Width reserved after the last character so a caller can overlay a
  /// footer there; the paragraph wraps it to a new line when it doesn't fit.
  /// Ignored when the content contains tables.
  final double? trailingInset;

  /// Identifies the message in [SpoilerReveals] so revealed spoilers stay
  /// revealed when the bubble is rebuilt; without it they reset with the
  /// widget.
  final String? spoilerScope;

  /// Identifies the message in [ExpandedDetails]; without it `<details>`
  /// collapse again when the bubble is rebuilt.
  final MessageDetailsScope? detailsScope;

  /// The message whose reply quotes what is selected in this text; see
  /// [MessageTextSelection].
  final String? quotableMessageId;

  const MessageText({
    super.key,
    required this.text,
    this.formattedText,
    this.document,
    required this.style,
    this.textAlign = TextAlign.start,
    this.onMentionTap,
    this.mentionColors,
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
        : MessageDocumentCache.instance._obtain(html, this.document);
    final content = document == null || !document.hasBlocks
        ? _MessageParagraph(
            text: text,
            markup: document?.markup,
            style: style,
            textAlign: textAlign,
            onMentionTap: onMentionTap,
            mentionColors: mentionColors,
            linkColor: linkColor,
            trailingInset: trailingInset,
            spoilerScope: spoilerScope,
          )
        : _MessageDocumentView(
            document: document,
            style: style,
            textAlign: textAlign,
            onMentionTap: onMentionTap,
            mentionColors: mentionColors,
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
abstract final class MessageTextSelection {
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

/// Asks the message bubble around the text to open its menu at [position].
class MessageMenuRequest extends Notification {
  final Offset position;

  const MessageMenuRequest(this.position);
}

/// A [SelectionArea] without a context menu of its own: the message's menu
/// opens instead, and offers to reply with a quote of the selection.
///
/// A long press that isn't the mouse's opens that menu too. The selection
/// area would otherwise claim it to select a word, because the recognizer
/// nearest the text wins and the bubble's is further out; so one sits inside
/// the area, and selecting by touch stays with the menu's "Select text".
class _QuotableSelectionArea extends StatefulWidget {
  final String? messageId;
  final Widget child;

  const _QuotableSelectionArea({required this.messageId, required this.child});

  @override
  State<_QuotableSelectionArea> createState() => _QuotableSelectionAreaState();
}

class _QuotableSelectionAreaState extends State<_QuotableSelectionArea> {
  static final Set<PointerDeviceKind> _menuLongPressDevices = {
    ...PointerDeviceKind.values,
  }..remove(PointerDeviceKind.mouse);

  void _handleSelectionChanged(SelectedContent? content) {
    final messageId = widget.messageId;
    if (messageId == null) {
      return;
    }
    MessageTextSelection._update(this, messageId, content?.plainText);
  }

  @override
  void didUpdateWidget(_QuotableSelectionArea oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.messageId != widget.messageId) {
      MessageTextSelection._release(this);
    }
  }

  @override
  void dispose() {
    MessageTextSelection._release(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SelectionArea(
      contextMenuBuilder: (_, _) => const SizedBox.shrink(),
      onSelectionChanged: _handleSelectionChanged,
      child: widget.messageId == null
          ? widget.child
          : GestureDetector(
              // Opaque because the area also selects from the gaps between
              // the blocks of a message, where no text is hit.
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              supportedDevices: _menuLongPressDevices,
              onLongPressStart: (details) =>
                  MessageMenuRequest(details.globalPosition).dispatch(context),
              child: widget.child,
            ),
    );
  }
}

bool get _supportsInlineMessageSelection =>
    isDesktopPlatform(defaultTargetPlatform);

/// A single paragraph of message text with quote bars, code backgrounds and
/// mention pills painted behind a regular [Text.rich].
class _MessageParagraph extends StatefulWidget {
  final String text;

  /// The formatting of [text], or null for a message without
  /// `formatted_body`.
  final _MessageMarkup? markup;
  final TextStyle style;
  final TextAlign textAlign;
  final ValueChanged<String>? onMentionTap;
  final MentionColors? mentionColors;
  final Color? linkColor;
  final double? trailingInset;
  final String? spoilerScope;

  const _MessageParagraph({
    required this.text,
    this.markup,
    required this.style,
    this.textAlign = TextAlign.start,
    this.onMentionTap,
    this.mentionColors,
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
  final List<_CodeBlockHighlight> _awaitedHighlights = [];
  late _MessageParagraphContent _content;
  late TextSpan _span;
  List<_PaintedUnderline> _underlines = const [];
  final _UnderlineLayout _underlineLayout = _UnderlineLayout();
  Set<int> _revealedSpoilers = const {};
  AppLocalizations? _l10n;
  AppFonts? _fonts;
  CodeColors? _codeColors;

  late final SpoilerReveals _reveals = context.account.part(SpoilerReveals.of);

  @override
  void initState() {
    super.initState();
    _reveals.addListener(_handleSpoilerRevealsChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Spoiler labels in the cached span are localized, its code and emoji
    // spans name font families, and its code tokens have theme colors.
    final l10n = context.l10n;
    final fonts = AppFonts.of(context);
    final codeColors = CodeColors.of(context);
    if (l10n != _l10n || fonts != _fonts || codeColors != _codeColors) {
      _l10n = l10n;
      _fonts = fonts;
      _codeColors = codeColors;
      _rebuild();
    }
  }

  @override
  void didUpdateWidget(covariant _MessageParagraph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.markup != widget.markup ||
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
    _reveals.removeListener(_handleSpoilerRevealsChanged);
    _forgetAwaitedHighlights();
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
            _reveals.isRevealed(_spoilerKey(spoiler.index)))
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
      _reveals.reveal(key);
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
      markup: widget.markup,
    );
    _revealedSpoilers = _resolveRevealedSpoilers();
    _awaitHighlights();
    final fonts = _fonts!;
    final underlines = <_PaintedUnderline>[];
    _span = withEmojiFont(
      _buildSpan(_content, fonts, underlines),
      fonts.emoji,
    ) as TextSpan;
    _underlines = List.unmodifiable(underlines);
  }

  void _awaitHighlights() {
    _forgetAwaitedHighlights();
    for (final block in _content.codeBlockRanges) {
      final highlight = block.highlight;
      if (highlight != null && highlight.isPending) {
        highlight.addListener(_handleHighlightRead);
        _awaitedHighlights.add(highlight);
        highlight.readAfterFrame();
      }
    }
  }

  void _forgetAwaitedHighlights() {
    for (final highlight in _awaitedHighlights) {
      highlight.removeListener(_handleHighlightRead);
    }
    _awaitedHighlights.clear();
  }

  void _handleHighlightRead() => setState(_rebuild);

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
    final underlines = _underlines;
    final strutTextStyle = underlines.isEmpty
        ? null
        : DefaultTextStyle.of(context).style.merge(widget.style);
    final text = LineSelectionHighlight(
      child: Text.rich(
        _span,
        key: _paragraphKey,
        textAlign: widget.textAlign,
        // A bubble as wide as the longest line keeps the same distance to
        // the text on both sides.
        textWidthBasis: TextWidthBasis.longestLine,
        // Lets the underline painter find each line's baseline.
        strutStyle: strutTextStyle == null
            ? null
            : StrutStyle.fromTextStyle(strutTextStyle),
      ),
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
        content.inlineCodeRanges.isEmpty &&
        content.mentionRanges.isEmpty &&
        content.horizontalRules.isEmpty &&
        underlines.isEmpty &&
        hiddenSpoilers.isEmpty) {
      return paragraph;
    }

    final paragraphOffset = Offset(leftInset, verticalInset);
    final foreground =
        widget.style.color ?? Theme.of(context).colorScheme.onSurface;
    final paddedParagraph = Padding(
      padding: EdgeInsets.fromLTRB(
        leftInset,
        verticalInset,
        rightInset,
        verticalInset,
      ),
      child: paragraph,
    );
    return CustomPaint(
      painter: _MessageParagraphDecorationPainter(
        paragraphKey: _paragraphKey,
        paragraphOffset: paragraphOffset,
        content: content,
        foreground: foreground,
        inlineCodeBackground: _inlineCodeBackground(foreground),
        mentionBackground: _mentionColors.background,
      ),
      // Over the underlines, which are over the text.
      foregroundPainter: hiddenSpoilers.isEmpty
          ? null
          : _SpoilerMaskPainter(
              paragraphKey: _paragraphKey,
              paragraphOffset: paragraphOffset,
              spoilers: maskedSpoilers,
              color: foreground,
            ),
      child: strutTextStyle == null
          ? paddedParagraph
          : CustomPaint(
              foregroundPainter: _UnderlinePainter(
                paragraphKey: _paragraphKey,
                paragraphOffset: paragraphOffset,
                content: content,
                underlines: underlines,
                strutTextStyle: strutTextStyle,
                textScaler: MediaQuery.textScalerOf(context),
                devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
                layout: _underlineLayout,
              ),
              child: paddedParagraph,
            ),
    );
  }

  /// The spans of [content]. The underlines they need are added to
  /// [underlines] instead, for [_UnderlinePainter].
  TextSpan _buildSpan(
    _MessageParagraphContent content,
    AppFonts fonts,
    List<_PaintedUnderline> underlines,
  ) {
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
          children.add(
            _runSpan(
              content,
              run,
              style,
              fonts,
              spoilerLabels,
              underlines: underlines,
            ),
          );
          cursor = run.end;
          index++;
          continue;
        }
        final scriptStyle = style.copyWith(
          fontSize: (style.fontSize ?? 14) * _scriptScale,
        );
        final scriptChildren = <InlineSpan>[];
        final scriptCode = <TextRange>[];
        var scriptLength = 0;
        while (index < runs.length && runs[index].end <= segment.end) {
          final scriptRun = runs[index];
          final span = _runSpan(
            content,
            scriptRun,
            scriptStyle,
            fonts,
            spoilerLabels,
          );
          final end =
              scriptLength +
              span.toPlainText(includeSemanticsLabels: false).length;
          if (_hasInlineCodeBackground(content.codeBlockRanges, scriptRun)) {
            final last = scriptCode.lastOrNull;
            if (last != null && last.end == scriptLength) {
              scriptCode.last = TextRange(start: last.start, end: end);
            } else {
              scriptCode.add(TextRange(start: scriptLength, end: end));
            }
          }
          scriptLength = end;
          scriptChildren.add(span);
          index++;
        }
        children.add(
          _scriptSpan(
            withEmojiFont(
              TextSpan(style: scriptStyle, children: scriptChildren),
              fonts.emoji,
            ),
            superscript: segment.superscript,
            code: scriptCode,
            codeBackground: _inlineCodeBackground(
              style.color ?? Theme.of(context).colorScheme.onSurface,
            ),
          ),
        );
        cursor = segment.end;
      }
    } else {
      for (final link in content.linkRanges) {
        _addTextWithInlineImages(children, content, cursor, link.start);
        final linkStyle = _linkStyle(style, widget.linkColor);
        underlines.add(
          _PaintedUnderline(
            start: link.start,
            end: link.end,
            color:
                linkStyle.decorationColor ??
                linkStyle.color ??
                Theme.of(context).colorScheme.onSurface,
            fontSize: style.fontSize ?? 14,
          ),
        );
        children.add(
          TextSpan(
            text: text.substring(link.start, link.end),
            style: _withoutUnderline(linkStyle),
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
  ///
  /// The script is a paragraph of its own, out of reach of the decoration
  /// painter, so its [code] ranges get their background here.
  WidgetSpan _scriptSpan(
    InlineSpan span, {
    required bool superscript,
    required List<TextRange> code,
    required Color codeBackground,
  }) {
    final text = LineSelectionHighlight(child: Text.rich(span));
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: FractionalTranslation(
        translation: Offset(0, superscript ? -0.35 : 0.22),
        child: code.isEmpty
            ? text
            : InlineCodeParagraphBackdrop(
                ranges: code,
                color: codeBackground,
                scale: _scriptScale,
                child: text,
              ),
      ),
    );
  }

  static Color _inlineCodeBackground(Color foreground) =>
      foreground.withValues(alpha: 0.15);

  MentionColors get _mentionColors =>
      widget.mentionColors ??
      MentionColors.regular(Theme.of(context).colorScheme);

  /// With [underlines], the run's underline is left to
  /// [_UnderlinePainter] and added there; a script is a
  /// paragraph of its own out of the painter's reach and keeps the engine's.
  TextSpan _runSpan(
    _MessageParagraphContent content,
    _MessageMarkupRun run,
    TextStyle style,
    AppFonts fonts,
    Set<int> spoilerLabels, {
    List<_PaintedUnderline>? underlines,
  }) {
    final text = content.text;
    final foreground = style.color ?? Theme.of(context).colorScheme.onSurface;
    var runStyle = _styleForMarkupRun(
      style,
      run,
      linkColor: widget.linkColor,
      fonts: fonts,
    );
    if (run.mention && run.mentionUserId != null) {
      runStyle = runStyle.copyWith(color: _mentionColors.foreground);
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
        backgroundColor: foreground.withValues(alpha: 0.1),
      );
    }
    if (underlines != null &&
        (runStyle.decoration?.contains(TextDecoration.underline) ?? false)) {
      underlines.add(
        _PaintedUnderline(
          start: run.start,
          end: run.end,
          color: runStyle.decorationColor ?? runStyle.color ?? foreground,
          fontSize: (style.fontSize ?? 14) * _headingScale(run.headingLevel),
        ),
      );
      runStyle = _withoutUnderline(runStyle);
    }
    final tokens = spoilerIndex == null
        ? _tokenSpans(content, run, foreground)
        : null;
    return TextSpan(
      text: tokens == null ? text.substring(run.start, run.end) : null,
      children: tokens,
      style: runStyle,
      mouseCursor: run.link || run.mention ? SystemMouseCursors.click : null,
      recognizer: run.link && run.linkUrl != null
          ? _linkRecognizer(run.linkUrl!)
          : run.mention && run.mentionUserId != null
          ? _mentionRecognizer(run.mentionUserId!)
          : null,
    );
  }

  /// The text of [run] with its tokens colored, if it is in a highlighted
  /// code block. What the sender colored or linked keeps that look.
  List<InlineSpan>? _tokenSpans(
    _MessageParagraphContent content,
    _MessageMarkupRun run,
    Color foreground,
  ) {
    if (!run.code || run.link || run.mention || run.color != null) {
      return null;
    }
    final block = content.codeBlockRanges
        .where((block) => block.start <= run.start && run.start < block.end)
        .firstOrNull;
    final tokens = block?.highlight?.tokens;
    if (block == null || tokens == null) {
      return null;
    }
    final palette = _codeColors!.on(foreground);
    final text = content.text;
    final spans = <InlineSpan>[];
    var cursor = run.start;
    for (var index = 0; index + 2 < tokens.length; index += 3) {
      final start = math.max(block.start + tokens[index], cursor);
      final end = math.min(block.start + tokens[index + 1], run.end);
      if (start >= end) {
        continue;
      }
      if (start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, start)));
      }
      spans.add(
        TextSpan(
          text: text.substring(start, end),
          style: TextStyle(
            color: palette.of(CodeToken.values[tokens[index + 2]]),
          ),
        ),
      );
      cursor = end;
    }
    if (cursor < run.end) {
      spans.add(TextSpan(text: text.substring(cursor, run.end)));
    }
    return spans;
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
      ..onTap = () => openMessageLink(url, onMentionTap: widget.onMentionTap);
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
  static const double codeBlockInset = 8;
  static const double codeBlockVerticalInset = 6;
  static const Radius codeBlockRadius = Radius.circular(10);
  static const double horizontalRuleMinWidth = 96;

  final String text;
  final List<_MessageMarkupRun> runs;
  final List<_MessageTextRange> quoteRanges;
  final List<_MessageCodeBlockRange> codeBlockRanges;

  /// Code outside code blocks that [_MessageParagraphDecorationPainter]
  /// paints a background for, with adjacent runs joined.
  final List<_MessageTextRange> inlineCodeRanges;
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
    this.inlineCodeRanges = const [],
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
    required _MessageMarkup? markup,
  }) {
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
      inlineCodeRanges: _inlineCodeRanges(markup),
      linkRanges: markup.linkRanges,
      mentionRanges: markup.mentionRanges,
      inlineImages: markup.inlineImages,
      spoilerRanges: markup.spoilerRanges,
      horizontalRules: markup.horizontalRules,
      scriptSegments: markup.scriptSegments,
    );
  }

  static List<_MessageTextRange> _inlineCodeRanges(_MessageMarkup markup) {
    final ranges = <_MessageTextRange>[];
    for (final run in markup.runs) {
      if (run.scriptIndex != null ||
          !_hasInlineCodeBackground(markup.codeBlockRanges, run)) {
        continue;
      }
      final last = ranges.lastOrNull;
      if (last != null && last.end == run.start) {
        ranges[ranges.length - 1] = _MessageTextRange(
          start: last.start,
          end: run.end,
        );
      } else {
        ranges.add(_MessageTextRange(start: run.start, end: run.end));
      }
    }
    return ranges;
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
}

/// An underline of the text from [start] to [end] that
/// [_UnderlinePainter] draws in place of the engine.
///
/// The engine takes the thickness and position of an underline from the font
/// of each run, so it steps where a link falls back to another font, as for
/// CJK, emoji or U+2011 beside Latin text, and its fractional thickness covers
/// one or two pixels depending on where a line lands.
@immutable
class _PaintedUnderline {
  final int start;
  final int end;
  final Color color;

  /// The unscaled font size the underline is measured from, which a run's
  /// code or spoiler label shrinking leaves alone.
  final double fontSize;

  const _PaintedUnderline({
    required this.start,
    required this.end,
    required this.color,
    required this.fontSize,
  });

  @override
  bool operator ==(Object other) =>
      other is _PaintedUnderline &&
      other.start == start &&
      other.end == end &&
      other.color == color &&
      other.fontSize == fontSize;

  @override
  int get hashCode => Object.hash(start, end, color, fontSize);
}

class _MessageParagraphDecorationPainter extends CustomPainter {
  final GlobalKey paragraphKey;
  final Offset paragraphOffset;
  final _MessageParagraphContent content;
  final Color foreground;
  final Color inlineCodeBackground;
  final Color mentionBackground;
  final _InlineCodeLayout _inlineCodeLayout = _InlineCodeLayout();

  _MessageParagraphDecorationPainter({
    required this.paragraphKey,
    required this.paragraphOffset,
    required this.content,
    required this.foreground,
    required this.inlineCodeBackground,
    required this.mentionBackground,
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
    _paintInlineCode(canvas, paragraph);
    _paintMentions(canvas, paragraph);
    _paintQuotes(canvas, paragraph);
    _paintHorizontalRules(canvas, paragraph);
  }

  void _paintHorizontalRules(Canvas canvas, RenderParagraph paragraph) {
    if (content.horizontalRules.isEmpty) {
      return;
    }
    final paint = Paint()
      ..color = foreground.withValues(alpha: 0.35)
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
    final paint = Paint()..color = foreground.withValues(alpha: 0.15);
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
        RRect.fromRectAndRadius(rect, _MessageParagraphContent.codeBlockRadius),
        paint,
      );
    }
  }

  void _paintInlineCode(Canvas canvas, RenderParagraph paragraph) {
    if (content.inlineCodeRanges.isEmpty) {
      return;
    }
    InlineCodeBackground.paint(
      canvas,
      _inlineCodeLayout.linesFor(paragraph, content),
      Paint()..color = inlineCodeBackground,
      offset: paragraphOffset,
    );
  }

  void _paintMentions(Canvas canvas, RenderParagraph paragraph) {
    if (content.mentionRanges.isEmpty) {
      return;
    }
    const verticalPadding = 3.0;
    const horizontalPadding = 5.0;
    final paint = Paint()..color = mentionBackground;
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
      ..color = foreground.withValues(alpha: 0.45)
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
        oldDelegate.foreground != foreground ||
        oldDelegate.inlineCodeBackground != inlineCodeBackground ||
        oldDelegate.mentionBackground != mentionBackground;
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

/// Draws the [underlines] of a paragraph over its text, so that the
/// background of a run doesn't cover them, each a whole number of device
/// pixels thick, without antialiasing, at the same distance below each
/// line's baseline.
class _UnderlinePainter extends CustomPainter {
  /// Of the font size, like the underline metrics of common text fonts.
  static const double underlineThickness = 0.075;
  static const double underlineCenterBelowBaseline = 0.125;

  final GlobalKey paragraphKey;
  final Offset paragraphOffset;
  final _MessageParagraphContent content;
  final List<_PaintedUnderline> underlines;

  /// The style of the paragraph's strut, which tells each line's baseline.
  final TextStyle strutTextStyle;
  final TextScaler textScaler;
  final double devicePixelRatio;
  final _UnderlineLayout layout;

  const _UnderlinePainter({
    required this.paragraphKey,
    required this.paragraphOffset,
    required this.content,
    required this.underlines,
    required this.strutTextStyle,
    required this.textScaler,
    required this.devicePixelRatio,
    required this.layout,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paragraph = _findRenderParagraph(
      paragraphKey.currentContext?.findRenderObject(),
    );
    if (paragraph == null || !paragraph.hasSize) {
      return;
    }
    final paint = Paint()..isAntiAlias = false;
    for (final (:rect, :color) in layout.rectsFor(paragraph, this)) {
      canvas.drawRect(rect.shift(paragraphOffset), paint..color = color);
    }
  }

  @override
  bool shouldRepaint(covariant _UnderlinePainter oldDelegate) {
    return oldDelegate.paragraphKey != paragraphKey ||
        oldDelegate.paragraphOffset != paragraphOffset ||
        oldDelegate.content != content ||
        !listEquals(oldDelegate.underlines, underlines) ||
        oldDelegate.strutTextStyle != strutTextStyle ||
        oldDelegate.textScaler != textScaler ||
        oldDelegate.devicePixelRatio != devicePixelRatio ||
        oldDelegate.layout != layout;
  }
}

/// How often [_UnderlineLayout] measured a paragraph or a strut.
@visibleForTesting
int underlineMeasurementsForTesting = 0;

/// The underline rects of a laid-out paragraph, kept while its text, size and
/// underlines stay the same so that repaints, as while selecting, don't
/// measure the text again.
class _UnderlineLayout {
  /// How far apart two boxes on a line may be and still get one underline.
  static const double _touching = 0.5;

  TextStyle? _strutTextStyle;
  TextScaler? _strutTextScaler;
  double? _strutAscent;

  Size? _size;
  InlineSpan? _text;
  List<_PaintedUnderline>? _underlines;
  double? _devicePixelRatio;
  List<({Rect rect, Color color})> _rects = const [];

  List<({Rect rect, Color color})> rectsFor(
    RenderParagraph paragraph,
    _UnderlinePainter painter,
  ) {
    final strutAscent = _strutAscentOf(
      painter.strutTextStyle,
      painter.textScaler,
    );
    if (paragraph.size == _size &&
        identical(paragraph.text, _text) &&
        identical(painter.underlines, _underlines) &&
        painter.devicePixelRatio == _devicePixelRatio) {
      return _rects;
    }
    _size = paragraph.size;
    _text = paragraph.text;
    _underlines = painter.underlines;
    _devicePixelRatio = painter.devicePixelRatio;
    underlineMeasurementsForTesting++;
    if (strutAscent == null) {
      return _rects = const [];
    }
    final devicePixelRatio = painter.devicePixelRatio;
    final rects = <({Rect rect, Color color})>[];
    for (final underline in painter.underlines) {
      final fontSize = painter.textScaler.scale(underline.fontSize);
      final devicePixels = math.max(
        1.0,
        (fontSize * _UnderlinePainter.underlineThickness * devicePixelRatio)
            .roundToDouble(),
      );
      final thickness = devicePixels / devicePixelRatio;
      final boxes = paragraph.getBoxesForSelection(
        painter.content.paragraphSelection(underline.start, underline.end),
        boxHeightStyle: ui.BoxHeightStyle.strut,
      );
      for (final segment in _underlineSegments(boxes, touching: _touching)) {
        final center =
            segment.top +
            strutAscent +
            fontSize * _UnderlinePainter.underlineCenterBelowBaseline;
        rects.add((
          rect: Rect.fromLTRB(
            segment.left,
            center - thickness / 2,
            segment.right,
            center + thickness / 2,
          ),
          color: underline.color,
        ));
      }
    }
    return _rects = rects;
  }

  /// How far each line's baseline is below the top of its strut boxes,
  /// which is the same on every line: a line of the strut's own text tells.
  double? _strutAscentOf(TextStyle style, TextScaler textScaler) {
    if (style == _strutTextStyle && textScaler == _strutTextScaler) {
      return _strutAscent;
    }
    underlineMeasurementsForTesting++;
    final template = TextPainter(
      text: TextSpan(text: ' ', style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      strutStyle: StrutStyle.fromTextStyle(style),
    )..layout();
    final boxes = template.getBoxesForSelection(
      const TextSelection(baseOffset: 0, extentOffset: 1),
      boxHeightStyle: ui.BoxHeightStyle.strut,
    );
    final baseline = template.computeDistanceToActualBaseline(
      TextBaseline.alphabetic,
    );
    template.dispose();
    _strutTextStyle = style;
    _strutTextScaler = textScaler;
    // Measured anew, the cached rects may sit at the old baseline.
    _size = null;
    return _strutAscent = boxes.isEmpty ? null : baseline - boxes.first.top;
  }
}

/// The visually continuous stretches of [boxes] on each line, with the top
/// of that line: the logical range of a link can be split on a line by text
/// in the other direction, which its underline must leave out.
///
/// Sorted once rather than searched box by box, as a link can span thousands
/// of lines.
List<({double left, double right, double top})> _underlineSegments(
  List<TextBox> boxes, {
  required double touching,
}) {
  final sorted = [
    for (final box in boxes)
      if (box.right > box.left) box,
  ]..sort((a, b) => a.top.compareTo(b.top));
  final segments = <({double left, double right, double top})>[];
  var lineStart = 0;
  while (lineStart < sorted.length) {
    final top = sorted[lineStart].top;
    var lineEnd = lineStart + 1;
    while (lineEnd < sorted.length && sorted[lineEnd].top - top < 1) {
      lineEnd++;
    }
    final line = sorted.sublist(lineStart, lineEnd)
      ..sort((a, b) => a.left.compareTo(b.left));
    var left = line.first.left;
    var right = line.first.right;
    for (final box in line.skip(1)) {
      if (box.left > right + touching) {
        segments.add((left: left, right: right, top: top));
        left = box.left;
      }
      right = math.max(right, box.right);
    }
    segments.add((left: left, right: right, top: top));
    lineStart = lineEnd;
  }
  return segments;
}

/// The inline code rects of a laid-out paragraph, kept while its size and
/// text stay the same so that repaints don't measure the text again.
class _InlineCodeLayout {
  Size? _size;
  InlineSpan? _text;
  List<Rect> _lines = const [];

  List<Rect> linesFor(
    RenderParagraph paragraph,
    _MessageParagraphContent content,
  ) {
    if (paragraph.size == _size && identical(paragraph.text, _text)) {
      return _lines;
    }
    _size = paragraph.size;
    _text = paragraph.text;
    final text = paragraph.text.toPlainText(includeSemanticsLabels: false);
    _lines = [
      for (final range in content.inlineCodeRanges)
        ...InlineCodeBackground.lineRectsOf(
          text: text,
          range: content.paragraphSelection(range.start, range.end),
          boxesFor: paragraph.getBoxesForSelection,
          positionAt: paragraph.getPositionForOffset,
        ),
    ];
    return _lines;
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

double _headingScale(int? level) => switch (level) {
  1 => 1.6,
  2 => 1.45,
  3 => 1.3,
  4 => 1.18,
  5 => 1.08,
  _ => 1.0,
};

/// [style] with its underline left to [_UnderlinePainter].
TextStyle _withoutUnderline(TextStyle style) {
  final decoration = style.decoration;
  if (decoration == null || !decoration.contains(TextDecoration.underline)) {
    return style;
  }
  return style.copyWith(
    decoration: decoration.contains(TextDecoration.lineThrough)
        ? TextDecoration.lineThrough
        : TextDecoration.none,
  );
}

TextStyle _styleForMarkupRun(
  TextStyle baseStyle,
  _MessageMarkupRun run, {
  Color? linkColor,
  required AppFonts fonts,
}) {
  final baseFontSize = baseStyle.fontSize ?? 14;
  final headingScale = _headingScale(run.headingLevel);
  final decoration = <TextDecoration>[
    if (run.strike) TextDecoration.lineThrough,
    if (run.link || run.underline) TextDecoration.underline,
  ];

  final textColor =
      run.color ?? (run.link ? linkColor ?? baseStyle.color : baseStyle.color);
  final style = baseStyle.copyWith(
    color: run.spoilerLabel ? textColor?.withValues(alpha: 0.7) : textColor,
    fontFamily: run.code ? fonts.monospace : baseStyle.fontFamily,
    fontFamilyFallback: run.code
        ? fonts.monospaceFontFamilyFallback
        : baseStyle.fontFamilyFallback,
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

/// Whether [run] is code outside a code block with no background of its own;
/// a spoiler's tint or mask takes the place of the code background.
bool _hasInlineCodeBackground(
  List<_MessageTextRange> codeBlockRanges,
  _MessageMarkupRun run,
) {
  return run.code &&
      run.backgroundColor == null &&
      run.spoilerIndex == null &&
      !codeBlockRanges.any(
        (range) => run.start >= range.start && run.start < range.end,
      );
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
  final MentionColors? mentionColors;
  final Color? linkColor;
  final String? spoilerScope;
  final MessageDetailsScope? detailsScope;
  final int quoteDepth;

  const _MessageDocumentView({
    required this.document,
    required this.style,
    required this.textAlign,
    this.onMentionTap,
    this.mentionColors,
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
        children.add(_BlankLine(style: style));
      }
      final block = document.blocks[index];
      final blockScope = spoilerScope == null ? null : '$spoilerScope/$index';
      if (block.table case final table?) {
        children.add(
          _MessageTable(
            table: table,
            style: style,
            onMentionTap: onMentionTap,
            mentionColors: mentionColors,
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
            mentionColors: mentionColors,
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
            markup: markup,
            style: style,
            textAlign: textAlign,
            onMentionTap: onMentionTap,
            mentionColors: mentionColors,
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
      mentionColors: mentionColors,
      linkColor: linkColor,
      spoilerScope: scope,
      detailsScope: detailsScope,
      quoteDepth: quoteDepth,
    );
  }
}

/// The empty line that parts paragraphs within a text block, which keeps
/// blocks as far apart as the paragraphs around them.
class _BlankLine extends StatelessWidget {
  final TextStyle style;

  const _BlankLine({required this.style});

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: SelectionContainer.disabled(child: Text('', style: style)),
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
class MessageDetailsScope {
  final String roomId;
  final String? eventId;
  final String? transactionId;
  final String messageId;

  const MessageDetailsScope({
    required this.roomId,
    required this.eventId,
    required this.transactionId,
    required this.messageId,
  });

  factory MessageDetailsScope.of(String roomId, ChatMessage message) =>
      MessageDetailsScope(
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
      other is MessageDetailsScope &&
      other.roomId == roomId &&
      other.eventId == eventId &&
      other.transactionId == transactionId &&
      other.messageId == messageId;

  @override
  int get hashCode => Object.hash(roomId, eventId, transactionId, messageId);
}

/// `<details>` the user expanded during this session of the account, by message and
/// [_MessageDetailsData.identity], so they stay open when the bubble is
/// rebuilt after scrolling out of view and every bubble showing the same
/// message follows a toggle.
class ExpandedDetails extends ChangeNotifier {
  static const int _maxMessages = 2048;
  static final of = AccountPart<ExpandedDetails>((_) => ExpandedDetails._());

  final LinkedHashMap<String, Set<String>> _expanded =
      LinkedHashMap<String, Set<String>>();

  ExpandedDetails._();

  bool isExpanded(MessageDetailsScope scope, String identity) =>
      _expanded[scope._primaryKey]?.contains(identity) ?? false;

  /// Moves what was expanded while [scope] was a local echo to its event,
  /// where bubbles of the event in other timelines look for it.
  void adoptLocalEcho(MessageDetailsScope scope) {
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

  void setExpanded(MessageDetailsScope scope, String identity, bool expanded) {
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
  final MentionColors? mentionColors;
  final Color? linkColor;
  final String? scope;
  final MessageDetailsScope? detailsScope;
  final Widget body;

  const _MessageDetailsBlock({
    required this.details,
    required this.style,
    required this.textAlign,
    this.onMentionTap,
    this.mentionColors,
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
  late final ExpandedDetails _stored = context.account.part(ExpandedDetails.of);

  bool get _storedExpanded {
    final scope = widget.detailsScope;
    return scope != null && _stored.isExpanded(scope, widget.details.identity);
  }

  @override
  void initState() {
    super.initState();
    _adoptLocalEcho();
    _expanded = _storedExpanded;
    _stored.addListener(_handleStoredChange);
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
      _stored.adoptLocalEcho(scope);
    }
  }

  @override
  void dispose() {
    _stored.removeListener(_handleStoredChange);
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
      _stored.setExpanded(scope, widget.details.identity, expanded);
    }
    _setExpanded(expanded);
  }

  void _setExpanded(bool expanded) {
    HistoryViewportItem.keepInPlace(context);
    setState(() => _expanded = expanded);
  }

  @override
  Widget build(BuildContext context) {
    final style = widget.style;
    final details = widget.details;
    final summaryMarkup = details.summaryMarkup;
    final summary = summaryMarkup == null
        ? LineSelectionHighlight(
            child: Text(
              context.l10n.messageDetailsFallbackSummary,
              style: style,
            ),
          )
        : _MessageParagraph(
            text: summaryMarkup.text,
            markup: summaryMarkup,
            style: style,
            textAlign: widget.textAlign,
            onMentionTap: widget.onMentionTap,
            mentionColors: widget.mentionColors,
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
                duration: Motion.of(context).short3,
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
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        toggle,
        MotionReveal(
          // Other details in its place, as after an edit, are not these
          // closing.
          key: ValueKey(widget.details.identity),
          pace: RevealPace.inline,
          // Every frame of the change keeps the summary the user activated
          // where it is, as the change at once did; telling the history the
          // row resizes instead would hold some other row still and move the
          // summary away under the pointer.
          onResize: () => HistoryViewportItem.keepInPlace(context),
          child: _expanded
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: _MessageDocument.blockSpacing / 2),
                    widget.body,
                  ],
                )
              : null,
        ),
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
  final MentionColors? mentionColors;
  final Color? linkColor;
  final String? spoilerScope;

  const _MessageTable({
    required this.table,
    required this.style,
    this.onMentionTap,
    this.mentionColors,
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
      markup: cell.markup,
      style: cell.isHeader
          ? style.copyWith(fontWeight: FontWeight.w700)
          : style,
      textAlign: cell.textAlign,
      onMentionTap: onMentionTap,
      mentionColors: mentionColors,
      linkColor: linkColor,
      spoilerScope: spoilerScope == null ? null : '$spoilerScope/$row.$column',
    );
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
  return MessageText(
    text: text,
    formattedText: formattedText,
    style: style,
    linkColor: linkColor,
    spoilerScope: spoilerScope,
    detailsScope: message == null
        ? null
        : MessageDetailsScope.of(roomId, message),
    trailingInset: trailingInset,
    selectable: selectable,
  );
}
