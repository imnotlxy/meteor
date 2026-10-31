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

    layoutFingerprint = Object.hash(
      contentWidth,
      maxBubbleWidth,
      textDirection,
      textScaler.scale(1),
      locale,
      _styleFingerprint(_bodyStyle),
      _styleFingerprint(_incomingBodyStyle),
      _styleFingerprint(_senderStyle),
      _styleFingerprint(_systemStyle),
      _styleFingerprint(_typingStyle),
      _styleFingerprint(_historyStyle),
      _styleFingerprint(_timestampStyle),
      _styleFingerprint(_daySeparatorStyle),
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
  }) {
    if (isLoading) {
      return _historyVerticalPadding + _historySpinnerExtent;
    }

    if (hasFailed) {
      return _historyVerticalPadding + _historyRetryButtonExtent;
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
    final audioSource = message.audioSource;
    if (!message.hasAudio || audioSource == null) {
      return 0;
    }

    final key = _MessageAudioRepository.instance.buildKey(roomId, audioSource);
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
    return chromeExtent + textHeight;
  }

  double systemMessageExtent(ChatMessage message) {
    final textHeight = _estimateTextHeight(
      _messageTextForEstimate(message),
      _systemStyle,
      maxWidth: contentWidth - _systemHorizontalPadding,
    );
    return textHeight + 20;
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
    final audioHeight = message.hasAudio ? _audioContentExtent : 0.0;
    final fileHeight = message.video != null
        ? videoPreviewSize(message, bodyMaxWidth).height
        : message.hasFile
        ? _fileContentExtent
        : 0.0;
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
    // Mirror the placeholder the body appends for an inline footer as
    // trailing characters, so a wrapped footer counts as an extra line.
    final inlineFooterText = footerInlinesWithBody
        ? _inlineFooterEstimateText(message, bodyStyle)
        : '';
    final textHeight =
        message.isSticker ||
            message.body.isEmpty &&
                (message.hasImage || message.hasAudio || message.hasFile)
        ? 0.0
        : _estimateTextHeight(
                _messageTextForEstimate(message) + inlineFooterText,
                bodyStyle,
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
    return message.hasImage &&
        (message.body.isEmpty || message.isSticker) &&
        message.replyToEventId == null;
  }

  static const double _videoMaxWidth = 320;
  static const double _videoMaxHeight = 260;

  /// The still frame's size in the bubble, from the size the sender gave
  /// and widescreen without one.
  static Size videoPreviewSize(ChatMessage message, double maxWidth) {
    final video = message.video;
    if (video == null || maxWidth <= 0) {
      return Size.zero;
    }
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
    if (!message.hasImage || maxWidth <= 0) {
      return Size.zero;
    }

    final boundedWidth = message.isSticker
        ? math.min(maxWidth, _stickerMaxExtent)
        : maxWidth;
    final width = message.imageWidth;
    final height = message.imageHeight;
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

  String _inlineFooterEstimateText(ChatMessage message, TextStyle bodyStyle) {
    final footerWidth =
        _MessageBubbleFooter.measureWidth(
          message: message,
          style: _timestampStyle,
          textScaler: _textScaler,
        ) +
        _MessageBubbleFooter.inlineGap;
    final unitWidth = _textScaler.scale(bodyStyle.fontSize ?? 14) * 0.56;
    final units = (footerWidth / unitWidth).ceil();
    return ' ' * units;
  }

  String _messageTextForEstimate(ChatMessage message) {
    final formattedBody = message.formattedBody;
    if (formattedBody == null) {
      return _PlainTextQuoteParser(message.displayBody(_l10n)).parse().text;
    }
    final markup = _MessageMarkupCache.instance.obtain(formattedBody);
    if (markup.quoteRanges.isEmpty &&
        markup.runs.isEmpty &&
        markup.linkRanges.isEmpty) {
      return _PlainTextQuoteParser(markup.text).parse().text;
    }
    return markup.text;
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

  int _styleFingerprint(TextStyle style) {
    return Object.hashAll([
      style.fontFamily,
      style.fontFamilyFallback == null
          ? null
          : Object.hashAll(style.fontFamilyFallback!),
      style.fontSize,
      style.fontWeight,
      style.fontStyle,
      style.letterSpacing,
      style.wordSpacing,
      style.height,
      style.locale,
    ]);
  }
}
