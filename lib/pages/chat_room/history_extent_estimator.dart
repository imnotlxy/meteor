part of 'chat_room_page.dart';

class _HistoryExtentEstimator {
  static const double _systemHorizontalPadding = 56;
  static const double _bubbleHorizontalPadding = 28;
  static const double _bubbleVerticalPadding = 20;
  static const double _audioContentExtent = 48;
  static const double _fileContentExtent = 48;
  static const double _stickerMaxExtent = 180;
  static const double _audioTranscriptionTopPadding = 10;
  static const double _audioTranscriptionDividerExtent = 1;
  static const double _audioTranscriptionLabelGap = 9;
  static const double _audioTranscriptionLabelExtent = 16;
  static const double _audioTranscriptionBodyGap = 6;
  static const double _audioTranscriptionSettingsExtent = 32;
  static const double _audioTranscriptionNoteGap = 4;
  static const double _audioTranscriptionMinWidth = 224;
  static const double _audioTranscriptionMaxWidth = 320;
  static const double _senderBottomPadding = 4;
  static const double _senderMeRightPadding = 12;
  static const double _readReceiptExtent = 24;
  static const double _typingTopMargin = 10;
  static const double _typingMinHeight = 36;
  static const double _historyVerticalPadding = 32;
  static const double _historySpinnerExtent = 20;
  static const double _historyRetryButtonExtent = 32;
  static const double _historyPredecessorButtonGap = 4;
  static const double _replyPreviewExtent = 44;
  static const double _replyPreviewBottomGap = 8;

  late TextScaler _textScaler;
  late AppLocalizations _l10n;
  late TextStyle _bodyStyle;
  late TextStyle _incomingBodyStyle;
  late TextStyle _senderStyle;
  late TextStyle _systemStyle;
  late TextStyle _typingStyle;
  late TextStyle _historyStyle;
  late TextStyle _timestampStyle;
  late TextStyle _daySeparatorStyle;
  double contentWidth = 0;
  double maxBubbleWidth = 0;
  int layoutFingerprint = 0;

  // Text units and footer widths do not depend on the available width, so
  // they survive resizes and room switches and are only recomputed for new
  // message objects.
  static Expando<_MessageTextUnits> _textUnitsByMessage = Expando();
  // A footer is only a time of day and markers, so rooms share few widths.
  static final Map<(String, bool, bool), double> _footerWidths = {};
  static (Locale, TextScaler, TextStyle)? _textUnitsInputs;

  void updateContext({
    required BuildContext context,
    required double contentWidth,
    required double maxBubbleWidth,
    required double chatFontScale,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final textScaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.localeOf(context);
    final textDirection = Directionality.of(context);
    final bodyBaseStyle = _scaledChatTextStyle(
      textTheme.bodyMedium ?? const TextStyle(),
      chatFontScale,
    );
    final senderBaseStyle = _scaledChatTextStyle(
      textTheme.labelMedium ?? const TextStyle(),
      chatFontScale,
    );
    final smallBaseStyle = _scaledChatTextStyle(
      textTheme.bodySmall ?? const TextStyle(),
      chatFontScale,
    );

    this.contentWidth = contentWidth;
    this.maxBubbleWidth = maxBubbleWidth;
    _textScaler = textScaler;
    _l10n = context.l10n;
    _bodyStyle = bodyBaseStyle.copyWith(
      color: colorScheme.onPrimary,
      height: 1.3,
    );
    _incomingBodyStyle = bodyBaseStyle.copyWith(
      color: colorScheme.onSurface,
      height: 1.3,
    );
    _senderStyle = senderBaseStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w600,
    );
    _systemStyle = smallBaseStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w500,
      height: 1.35,
      fontStyle: FontStyle.normal,
    );
    _typingStyle = smallBaseStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w500,
    );
    _historyStyle = smallBaseStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w500,
    );
    _timestampStyle = _MessageTextStyles.timestampStyleFor(
      textTheme,
      chatFontScale,
    );
    _daySeparatorStyle = _MessageTextStyles.daySeparatorStyleFor(
      textTheme,
      colorScheme,
      chatFontScale,
    );

    final textUnitsInputs = (
      locale,
      textScaler,
      _measuredStyle(_timestampStyle),
    );
    if (_textUnitsInputs != textUnitsInputs) {
      _textUnitsInputs = textUnitsInputs;
      _textUnitsByMessage = Expando();
      _footerWidths.clear();
    }

    layoutFingerprint = Object.hash(
      contentWidth,
      maxBubbleWidth,
      textDirection,
      textScaler,
      locale,
      _measuredStyle(_bodyStyle),
      _measuredStyle(_incomingBodyStyle),
      _measuredStyle(_senderStyle),
      _measuredStyle(_systemStyle),
      _measuredStyle(_typingStyle),
      _measuredStyle(_historyStyle),
      _textUnitsInputs!.$3,
      _measuredStyle(_daySeparatorStyle),
    );
  }

  double get daySeparatorExtent {
    final labelHeight = _estimateTextHeight(
      // The longest same-year label: a weekday with a full month name.
      formatDaySeparatorLabel(
        DateTime(2026, 9, 16),
        DateTime(2026, 12, 31),
        _l10n,
      ),
      _daySeparatorStyle,
      maxWidth: contentWidth,
      maxLines: 1,
    );
    return _DaySeparator.verticalPadding +
        _DaySeparator.labelVerticalPadding * 2 +
        labelHeight;
  }

  double get unreadDividerExtent =>
      _UnreadDivider.verticalPadding * 2 +
      _estimateTextHeight(
        _l10n.messageListNewMessages,
        _daySeparatorStyle,
        maxWidth: contentWidth,
        maxLines: 1,
      );

  double typingIndicatorExtent(List<String> typingUsers) {
    final text = _formatTypingText(_l10n, typingUsers);
    final contentHeight = text == null
        ? 0.0
        : _estimateTextHeight(text, _typingStyle, maxWidth: contentWidth);
    return _typingTopMargin +
        (_typingMinHeight > contentHeight + 16
            ? _typingMinHeight
            : contentHeight + 16);
  }

  double historyPaginationExtent({
    required bool isLoading,
    required bool hasFailed,
    bool hasPredecessor = false,
  }) {
    if (isLoading) {
      return _historyVerticalPadding + _historySpinnerExtent;
    }

    if (hasFailed) {
      return _historyVerticalPadding + _historyRetryButtonExtent;
    }

    if (hasPredecessor) {
      return _historyVerticalPadding +
          _estimateTextHeight(
            _l10n.messageListPredecessorHint,
            _historyStyle,
            maxWidth: contentWidth,
          ) +
          _historyPredecessorButtonGap +
          _historyRetryButtonExtent;
    }

    return _historyVerticalPadding +
        _estimateTextHeight(
          _l10n.messageListBeginningOfRoom,
          _historyStyle,
          maxWidth: contentWidth,
        );
  }

  double audioTranscriptionExtent({
    required String roomId,
    required ChatMessage message,
    required double bodyMaxWidth,
  }) {
    if (message.content case AudioContent(:final audio)) {
      return _audioTranscriptionExtent(roomId, audio, bodyMaxWidth);
    }
    return 0;
  }

  double _audioTranscriptionExtent(
    String roomId,
    ChatAudio audio,
    double bodyMaxWidth,
  ) {
    final key = _MessageAudioRepository.instance.buildKey(roomId, audio.source);
    final snapshot = _MessageAudioTranscriptionRepository.instance.snapshotFor(
      key,
    );
    if (snapshot.status == _AudioTranscriptionStatus.idle) {
      return 0;
    }

    const chromeExtent =
        _audioTranscriptionTopPadding +
        _audioTranscriptionDividerExtent +
        _audioTranscriptionLabelGap +
        _audioTranscriptionLabelExtent +
        _audioTranscriptionBodyGap;
    final transcriptMaxWidth = bodyMaxWidth
        .clamp(_audioTranscriptionMinWidth, _audioTranscriptionMaxWidth)
        .toDouble();
    final text = snapshot.text ?? snapshot.message(_l10n) ?? '';
    final textHeight = _estimateTextHeight(
      text,
      _bodyStyle.copyWith(height: 1.35),
      maxWidth: transcriptMaxWidth,
    );
    final settingsHeight = snapshot.offersSettings
        ? _audioTranscriptionSettingsExtent
        : 0.0;
    final noteHeight = snapshot.mayBeIncomplete
        ? _audioTranscriptionNoteGap +
              _estimateTextHeight(
                _l10n.transcriptionMayBeIncomplete,
                _bodyStyle.copyWith(height: 1.35),
                maxWidth: transcriptMaxWidth,
              )
        : 0.0;
    return chromeExtent + textHeight + settingsHeight + noteHeight;
  }

  double systemMessageExtent(ChatMessage message) {
    if (message.content case CallContent(:final call)) {
      return callExtent(message, call);
    }
    final textHeight = _estimateTextHeight(
      _messageTextForEstimate(message),
      _systemStyle,
      maxWidth: contentWidth - _systemHorizontalPadding,
    );
    return textHeight + 20;
  }

  double callExtent(ChatMessage message, ChatCall call) {
    final textMaxWidth =
        math.min(contentWidth - 32, MessageCallTile.maxWidth) -
        2 * MessageCallTile.padding -
        MessageCallTile.iconSize -
        10;
    final titleStyle = _systemStyle.copyWith(fontWeight: FontWeight.w600);
    var textHeight = _estimateTextHeight(
      call.describe(_l10n),
      titleStyle,
      maxWidth: textMaxWidth,
    );
    for (final line in callTileDetails(_l10n, message: message, call: call)) {
      textHeight += _estimateTextHeight(
        line,
        _systemStyle,
        maxWidth: textMaxWidth,
      );
    }
    return 2 * (MessageCallTile.verticalMargin + MessageCallTile.padding) +
        math.max(textHeight, MessageCallTile.iconSize);
  }

  double messageBubbleExtent({
    required String roomId,
    required ChatMessage message,
    required bool showSenderName,
    required bool showAvatar,
    required bool hasReadReceipts,
    required bool hasThreadSummary,
  }) {
    final outerTopSpacing = showSenderName ? 12.0 : 2.0;
    final bodyStyle = _messageBodyStyleForMessage(
      message,
      message.isMe ? _bodyStyle : _incomingBodyStyle,
    );
    final bodyMaxWidth = maxBubbleWidth - _bubbleHorizontalPadding;
    final hasReplyPreview = message.replyToEventId != null;
    final isImageOnly = _HistoryExtentEstimator.isImageOnly(message);
    final imageMaxWidth = isImageOnly ? maxBubbleWidth : bodyMaxWidth;
    final imageSize = imagePreviewSize(message, imageMaxWidth);
    final imageHeight = imageSize.height;
    final (audioHeight, fileHeight) = switch (message.content) {
      AudioContent() => (_audioContentExtent, 0.0),
      VideoContent() => (0.0, videoPreviewSize(message, bodyMaxWidth).height),
      FileContent() => (0.0, _fileContentExtent),
      _ => (0.0, 0.0),
    };
    final transcriptionHeight = audioTranscriptionExtent(
      roomId: roomId,
      message: message,
      bodyMaxWidth: bodyMaxWidth,
    );
    final mediaHeight =
        imageHeight + audioHeight + fileHeight + transcriptionHeight;
    final formattedBody = message.formattedBody;
    final tableHeight = formattedBody == null
        ? 0.0
        : _MessageDocumentCache.instance
              .obtain(formattedBody)
              .additionalEstimatedHeight;
    final footerInlinesWithBody = _MessageBubbleFooter.canInlineWithBody(
      message,
    );
    final textHeight =
        message.isSticker || message.body.isEmpty && message.hasAttachment
        ? 0.0
        : _estimateMessageTextHeight(
                message,
                bodyStyle,
                inlineFooter: footerInlinesWithBody,
                maxWidth: bodyMaxWidth,
              ) +
              tableHeight;
    final mediaTextGap = mediaHeight > 0 && textHeight > 0 ? 8.0 : 0.0;
    final replyPreviewHeight = hasReplyPreview
        ? _replyPreviewExtent + _replyPreviewBottomGap
        : 0.0;
    final verticalPadding = isImageOnly ? 0.0 : _bubbleVerticalPadding;
    // Image-only bubbles overlay the footer on the image instead.
    final footerHeight = isImageOnly || footerInlinesWithBody
        ? 0.0
        : _MessageBubbleFooter.topGap +
              _estimateTextHeight(
                '00:00',
                _timestampStyle,
                maxWidth: bodyMaxWidth,
                maxLines: 1,
              );
    final bubbleHeight =
        replyPreviewHeight +
        mediaHeight +
        mediaTextGap +
        textHeight +
        footerHeight +
        verticalPadding;
    final senderHeight = showSenderName
        ? _estimateTextHeight(
                message.senderName,
                _senderStyle,
                maxWidth: message.isMe
                    ? maxBubbleWidth - _senderMeRightPadding
                    : maxBubbleWidth,
              ) +
              _senderBottomPadding
        : 0.0;
    final avatarHeight = showAvatar ? 30.0 : 0.0;
    final reactionsHeight = _reactionChipsHeight(message);
    final readReceiptHeight = hasReadReceipts ? _readReceiptExtent : 0.0;
    final threadSummaryHeight = hasThreadSummary
        ? _ThreadSummaryCard.topGap + _ThreadSummaryCard.height
        : 0.0;
    final contentHeight =
        senderHeight +
        bubbleHeight +
        reactionsHeight +
        threadSummaryHeight +
        readReceiptHeight;
    return outerTopSpacing +
        (contentHeight > avatarHeight ? contentHeight : avatarHeight);
  }

  double _reactionChipsHeight(ChatMessage message) {
    if (message.reactions.isEmpty) {
      return 0.0;
    }

    final estimatedChipWidth = message.reactions.fold<double>(48, (
      width,
      reaction,
    ) {
      final countWidth = reaction.count > 1
          ? 12.0 + reaction.count.toString().length * 7
          : 0.0;
      final keyWidth = reaction.isImage
          ? 36.0
          : (reaction.key.runes.length * 14.0).clamp(18.0, 96.0).toDouble();
      final chipWidth = 16 + keyWidth + countWidth;
      return chipWidth > width ? chipWidth : width;
    });
    final chipsPerRow = (maxBubbleWidth / estimatedChipWidth).floor().clamp(
      1,
      20,
    );
    final rowCount = (message.reactions.length / chipsPerRow).ceil();
    return 4 + rowCount * 24 + (rowCount - 1) * 4;
  }

  /// Whether the bubble is just the image, with the footer overlaid on it.
  /// A sticker's body is alt text rather than a caption, so it never counts.
  static bool isImageOnly(ChatMessage message) {
    return switch (message.content) {
      StickerContent() => message.replyToEventId == null,
      ImageContent() => message.body.isEmpty && message.replyToEventId == null,
      _ => false,
    };
  }

  static const double _videoMaxWidth = 320;
  static const double _videoMaxHeight = 260;

  /// The still frame's size in the bubble, from the size the sender gave
  /// and widescreen without one.
  static Size videoPreviewSize(ChatMessage message, double maxWidth) {
    final content = message.content;
    if (content is! VideoContent || maxWidth <= 0) {
      return Size.zero;
    }
    final video = content.video;
    final aspectRatio = video.aspectRatio ?? 16 / 9;
    var width = math.min(maxWidth, _videoMaxWidth);
    var height = width / aspectRatio;
    if (height > _videoMaxHeight) {
      height = _videoMaxHeight;
      width = height * aspectRatio;
    }
    return Size(width, height);
  }

  static Size imagePreviewSize(ChatMessage message, double maxWidth) {
    final image = message.image;
    if (image == null || maxWidth <= 0) {
      return Size.zero;
    }

    final boundedWidth = message.isSticker
        ? math.min(maxWidth, _stickerMaxExtent)
        : maxWidth;
    final width = image.width;
    final height = image.height;
    final maxHeight = message.isSticker ? boundedWidth : boundedWidth * 1.25;
    final upperBound = maxHeight < 260.0 ? maxHeight : 260.0;

    if (width == null || height == null || width <= 0 || height <= 0) {
      return Size(boundedWidth, upperBound < 180.0 ? upperBound : 180.0);
    }

    final naturalWidth = width.toDouble();
    final naturalHeight = height.toDouble();
    final scale = <double>[
      1,
      boundedWidth / naturalWidth,
      upperBound / naturalHeight,
    ].reduce((current, next) => next < current ? next : current);

    return Size(naturalWidth * scale, naturalHeight * scale);
  }

  _MessageTextUnits _messageTextUnits(ChatMessage message) {
    return _textUnitsByMessage[message] ??= _MessageTextUnits(
      paragraphUnits: [
        for (final paragraph in _messageTextForEstimate(message).split('\n'))
          _estimateTextUnits(paragraph),
      ],
      footerWidth: _footerWidths.putIfAbsent(
        (
          formatMessageTime(message.timestamp),
          message.isEdited,
          message.isPinned,
        ),
        () => _MessageBubbleFooter.measureWidth(
          message: message,
          style: _timestampStyle,
          textScaler: _textScaler,
        ),
      ),
    );
  }

  double _estimateMessageTextHeight(
    ChatMessage message,
    TextStyle style, {
    required bool inlineFooter,
    required double maxWidth,
  }) {
    final textUnits = _messageTextUnits(message);
    final fontSize = _textScaler.scale(style.fontSize ?? 14);
    final unitWidth = fontSize * 0.56;
    // Mirror the placeholder the body appends for an inline footer as
    // trailing spaces, so a wrapped footer counts as an extra line.
    final footerUnits = inlineFooter
        ? ((textUnits.footerWidth + _MessageBubbleFooter.inlineGap) / unitWidth)
              .ceil()
        : 0;
    final usableWidth = maxWidth.clamp(fontSize, double.infinity).toDouble();
    final unitsPerLine = (usableWidth / unitWidth)
        .clamp(1, double.infinity)
        .toDouble();
    final paragraphUnits = textUnits.paragraphUnits;
    var lineCount = 0;
    for (var index = 0; index < paragraphUnits.length; index++) {
      var units = paragraphUnits[index];
      if (index == paragraphUnits.length - 1) {
        // Added one space at a time, as measuring the appended spaces did, so
        // the rounding and thus the estimate stay bit-identical.
        for (var space = 0; space < footerUnits; space++) {
          units += 1.0;
        }
      }
      lineCount += (units / unitsPerLine).ceil().clamp(1, 1 << 20);
    }
    return lineCount * (fontSize * (style.height ?? 1.2));
  }

  String _messageTextForEstimate(ChatMessage message) {
    final formattedBody = message.bubbleFormattedBody(_l10n);
    if (formattedBody == null) {
      return message.bubbleBody(_l10n);
    }
    return _MessageDocumentCache.instance.obtain(formattedBody).estimatedText;
  }

  double _estimateTextHeight(
    String text,
    TextStyle style, {
    required double maxWidth,
    int? maxLines,
  }) {
    final fontSize = _textScaler.scale(style.fontSize ?? 14);
    final heightMultiplier = style.height ?? 1.2;
    final lineHeight = fontSize * heightMultiplier;
    final usableWidth = maxWidth.clamp(fontSize, double.infinity).toDouble();
    final unitsPerLine = (usableWidth / (fontSize * 0.56))
        .clamp(1, double.infinity)
        .toDouble();
    final estimatedLines = _estimateLineCount(text, unitsPerLine);
    final clampedLines = maxLines == null
        ? estimatedLines
        : estimatedLines.clamp(1, maxLines);
    return clampedLines * lineHeight;
  }

  int _estimateLineCount(String text, double unitsPerLine) {
    if (text.isEmpty) {
      return 1;
    }

    var lineCount = 0;
    for (final paragraph in text.split('\n')) {
      final units = _estimateTextUnits(paragraph);
      lineCount += (units / unitsPerLine).ceil().clamp(1, 1 << 20);
    }
    return lineCount;
  }

  double _estimateTextUnits(String text) {
    var units = 0.0;
    var unbrokenRunLength = 0;
    for (final rune in text.runes) {
      if (_isBreakRune(rune)) {
        unbrokenRunLength = 0;
      } else {
        unbrokenRunLength++;
      }

      if (_isWideRune(rune)) {
        units += 1.8;
      } else if (rune > 0xffff) {
        units += 1.4;
      } else if (unbrokenRunLength > 24) {
        units += 1.35;
      } else {
        units += 1.0;
      }
    }
    return units;
  }

  bool _isBreakRune(int rune) {
    return rune == 0x20 ||
        rune == 0x09 ||
        rune == 0x2f ||
        rune == 0x2d ||
        rune == 0x5f ||
        rune == 0x2e ||
        rune == 0x2c ||
        rune == 0x3a ||
        rune == 0x3b;
  }

  bool _isWideRune(int rune) {
    return (rune >= 0x1100 && rune <= 0x11ff) ||
        (rune >= 0x2e80 && rune <= 0xa4cf) ||
        (rune >= 0xac00 && rune <= 0xd7af) ||
        (rune >= 0xf900 && rune <= 0xfaff) ||
        (rune >= 0xff00 && rune <= 0xffef);
  }

  /// Only what changes how text lays out, so that color animations, e.g.
  /// while the theme switches, do not count as a new layout.
  static TextStyle _measuredStyle(TextStyle style) {
    return TextStyle(
      fontFamily: style.fontFamily,
      fontFamilyFallback: style.fontFamilyFallback,
      fontSize: style.fontSize,
      fontWeight: style.fontWeight,
      fontStyle: style.fontStyle,
      letterSpacing: style.letterSpacing,
      wordSpacing: style.wordSpacing,
      textBaseline: style.textBaseline,
      height: style.height,
      leadingDistribution: style.leadingDistribution,
      locale: style.locale,
      fontFeatures: style.fontFeatures,
      fontVariations: style.fontVariations,
    );
  }
}

/// The width-independent parts of a message's text estimate.
class _MessageTextUnits {
  /// Estimated character units of each line of the body.
  final List<double> paragraphUnits;
  final double footerWidth;

  const _MessageTextUnits({
    required this.paragraphUnits,
    required this.footerWidth,
  });
}

/// Estimates the body text of [message] in a bubble as wide as [maxWidth],
/// together with what the estimate was computed from.
@visibleForTesting
({
  double height,
  bool reusedTextUnits,
  String text,
  TextStyle style,
  TextScaler textScaler,
  double inlineFooterWidth,
  int layoutFingerprint,
})
estimateMessageTextForTesting(
  BuildContext context,
  ChatMessage message, {
  required double maxWidth,
  required bool inlineFooter,
}) {
  final estimator = _HistoryExtentEstimator()
    ..updateContext(
      context: context,
      contentWidth: maxWidth,
      maxBubbleWidth: maxWidth,
      chatFontScale: 1,
    );
  final reusedTextUnits =
      _HistoryExtentEstimator._textUnitsByMessage[message] != null;
  return (
    height: estimator._estimateMessageTextHeight(
      message,
      estimator._bodyStyle,
      inlineFooter: inlineFooter,
      maxWidth: maxWidth,
    ),
    reusedTextUnits: reusedTextUnits,
    text: estimator._messageTextForEstimate(message),
    style: estimator._bodyStyle,
    textScaler: estimator._textScaler,
    inlineFooterWidth:
        _MessageBubbleFooter.measureWidth(
          message: message,
          style: estimator._timestampStyle,
          textScaler: estimator._textScaler,
        ) +
        _MessageBubbleFooter.inlineGap,
    layoutFingerprint: estimator.layoutFingerprint,
  );
}
