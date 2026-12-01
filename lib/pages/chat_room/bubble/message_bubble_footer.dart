part of 'message_bubble.dart';

/// The bottom line of a bubble: send time plus an edited marker. On image-only
/// bubbles it is drawn as a scrim pill over the picture.
class MessageBubbleFooter extends StatelessWidget {
  /// Vertical gap when the footer gets its own row below the content.
  static const double topGap = 4;

  /// Horizontal gap between the last character of the body and the footer
  /// when they share a line.
  static const double inlineGap = 10;
  static const double _iconGap = 3;

  final ChatMessage message;
  final bool isMe;
  final TextStyle style;
  final bool overlaysImage;

  /// Opens the edit history from the edited marker.
  final VoidCallback? onShowEditHistory;

  const MessageBubbleFooter({
    super.key,
    required this.message,
    required this.isMe,
    required this.style,
    required this.overlaysImage,
    this.onShowEditHistory,
  });

  /// Whether the bubble ends with a body paragraph the footer can share a
  /// line with. Block layouts (tables, `<details>`, nested quotes) and polls
  /// have no free trailing space to borrow.
  static bool canInlineWithBody(ChatMessage message) {
    if (message.content is PollContent ||
        message.isSticker ||
        message.body.isEmpty) {
      return false;
    }
    final formattedBody = message.formattedBody;
    return formattedBody == null ||
        !MessageDocumentCache.instance.hasBlocks(
          formattedBody,
          document: message.document,
        );
  }

  static double _iconSize(TextStyle style) => (style.fontSize ?? 11) + 1;

  static double measureWidth({
    required ChatMessage message,
    required TextStyle style,
    required TextScaler textScaler,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: formatMessageTime(message.timestamp), style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final timeWidth = painter.width;
    painter.dispose();
    final iconCount = (message.isEdited ? 1 : 0) + (message.isPinned ? 1 : 0);
    return timeWidth +
        iconCount * (textScaler.scale(_iconSize(style)) + _iconGap);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final scrims = ScrimColors.of(context);
    final foreground = overlaysImage
        ? scrims.onScrim
        : isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.78)
        : colorScheme.onSurfaceVariant;
    final iconSize = MediaQuery.textScalerOf(context).scale(_iconSize(style));
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (message.isPinned) ...[
          Tooltip(
            message: context.l10n.messagePinned,
            child: Icon(Icons.push_pin, size: iconSize, color: foreground),
          ),
          const SizedBox(width: _iconGap),
        ],
        if (message.isEdited) ...[
          _EditedMarker(
            icon: Icon(Icons.edit_rounded, size: iconSize, color: foreground),
            onTap: onShowEditHistory,
          ),
          const SizedBox(width: _iconGap),
        ],
        Text(
          formatMessageTime(message.timestamp),
          style: style.copyWith(color: foreground),
          maxLines: 1,
        ),
      ],
    );

    if (!overlaysImage) {
      return content;
    }
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scrims.strong,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        child: content,
      ),
    );
  }
}

/// The footer's edited icon, which opens the edit history when tapped.
class _EditedMarker extends StatelessWidget {
  final Widget icon;
  final VoidCallback? onTap;

  const _EditedMarker({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final onTap = this.onTap;
    if (onTap == null) {
      return Tooltip(message: l10n.messageEdited, child: icon);
    }
    return Tooltip(
      message: l10n.messageEditedShowHistory,
      child: Semantics(
        button: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: icon,
          ),
        ),
      ),
    );
  }
}

/// Shrink-wraps the first child and places the second flush with the trailing
/// edge beneath it, so a footer can right-align without stretching the bubble
/// to its maximum width or requiring intrinsic sizing of the content.
class _ContentWithTrailingFooter extends MultiChildRenderObjectWidget {
  final double gap;
  final TextDirection textDirection;

  const _ContentWithTrailingFooter({
    required this.gap,
    required this.textDirection,
    required super.children,
  });

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderContentWithTrailingFooter(gap, textDirection);
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderContentWithTrailingFooter renderObject,
  ) {
    renderObject
      ..gap = gap
      ..textDirection = textDirection;
  }
}

class _TrailingFooterParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderContentWithTrailingFooter extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _TrailingFooterParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _TrailingFooterParentData> {
  double _gap;
  TextDirection _textDirection;

  _RenderContentWithTrailingFooter(this._gap, this._textDirection);

  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  set textDirection(TextDirection value) {
    if (_textDirection == value) return;
    _textDirection = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _TrailingFooterParentData) {
      child.parentData = _TrailingFooterParentData();
    }
  }

  @override
  void performLayout() {
    final content = firstChild;
    final footer = content == null ? null : childAfter(content);
    if (content == null || footer == null) {
      size = constraints.smallest;
      return;
    }

    final loose = constraints.loosen();
    content.layout(loose, parentUsesSize: true);
    footer.layout(loose, parentUsesSize: true);

    final width = math.max(content.size.width, footer.size.width);
    final height = content.size.height + _gap + footer.size.height;
    size = constraints.constrain(Size(width, height));

    final footerLeft = _textDirection == TextDirection.ltr
        ? size.width - footer.size.width
        : 0.0;
    final contentLeft = _textDirection == TextDirection.ltr
        ? 0.0
        : size.width - content.size.width;
    (content.parentData! as _TrailingFooterParentData).offset = Offset(
      contentLeft,
      0,
    );
    (footer.parentData! as _TrailingFooterParentData).offset = Offset(
      footerLeft,
      content.size.height + _gap,
    );
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    return _maxOverChildren((child) => child.getMinIntrinsicWidth(height));
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    return _maxOverChildren((child) => child.getMaxIntrinsicWidth(height));
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    return _sumOverChildren((child) => child.getMinIntrinsicHeight(width));
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    return _sumOverChildren((child) => child.getMaxIntrinsicHeight(width));
  }

  double _maxOverChildren(double Function(RenderBox child) measure) {
    var result = 0.0;
    var child = firstChild;
    while (child != null) {
      result = math.max(result, measure(child));
      child = childAfter(child);
    }
    return result;
  }

  double _sumOverChildren(double Function(RenderBox child) measure) {
    var result = 0.0;
    var child = firstChild;
    while (child != null) {
      if (child != firstChild) result += _gap;
      result += measure(child);
      child = childAfter(child);
    }
    return result;
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }
}
