part of 'message_bubble.dart';

@visibleForTesting
Widget bubbleReplyPreviewForTesting({
  required ChatMessage message,
  required VoidCallback onTap,
}) => _BubbleReplyPreview(
  message: message,
  details: null,
  isMe: false,
  chatFontScale: 1,
  onTap: onTap,
);

class _BubbleReplyPreview extends StatelessWidget {
  final ChatMessage? message;
  final ChatReplyDetails? details;
  final bool isMe;
  final double chatFontScale;
  final VoidCallback onTap;

  const _BubbleReplyPreview({
    required this.message,
    required this.details,
    required this.isMe,
    required this.chatFontScale,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final message = this.message;
    final fetched = details?.preview;
    final title =
        message?.senderName ?? fetched?.senderName ?? l10n.messageOriginal;
    final preview = message != null
        ? message.previewText(l10n)
        : fetched != null
        ? fetched.preview.describeBy(l10n, fetched.senderName)
        : switch (details?.status) {
            ChatReplyStatus.unavailable ||
            ChatReplyStatus.pending ||
            ChatReplyStatus.awaitingTimeline => l10n.messageReplyLoading,
            ChatReplyStatus.error => l10n.messageReplyUnavailable,
            ChatReplyStatus.ready || null => l10n.messageNotLoaded,
          };
    final foreground = isMe ? colorScheme.onPrimary : colorScheme.primary;
    final background = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.14)
        : colorScheme.primary.withValues(alpha: 0.08);
    final borderRadius = BorderRadius.circular(10);
    final previewColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.82)
        : colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      label: l10n.messageJumpToReplied,
      child: Material(
        color: background,
        borderRadius: borderRadius,
        child: InkWell(
          borderRadius: borderRadius,
          mouseCursor: SystemMouseCursors.click,
          overlayColor: WidgetStateProperty.resolveWith(
            (states) => foreground.withValues(
              alpha: states.contains(WidgetState.hovered) ? 0.08 : 0.1,
            ),
          ),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            child: Row(
              children: [
                Container(
                  width: 3,
                  height: 30,
                  decoration: BoxDecoration(
                    color: foreground,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: scaledChatTextStyleOrNull(
                          textTheme.labelSmall?.copyWith(
                            color: foreground,
                            fontWeight: FontWeight.w700,
                          ),
                          chatFontScale,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        preview,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: scaledChatTextStyleOrNull(
                          textTheme.bodySmall?.copyWith(
                            color: previewColor,
                            height: 1.2,
                          ),
                          chatFontScale,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A reply quote over the message body. The bubble is as wide as the wider
/// of the two, up to the widest bubble, and the quote is cut to fit, so a
/// short reply to a short message no longer stretches across (#841).
class _ReplyQuoteOverBody extends MultiChildRenderObjectWidget {
  final double gap;
  final TextDirection textDirection;

  _ReplyQuoteOverBody({
    required this.gap,
    required this.textDirection,
    required Widget quote,
    required Widget body,
  }) : super(children: [quote, body]);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderReplyQuoteOverBody(gap, textDirection);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderReplyQuoteOverBody renderObject,
  ) {
    renderObject
      ..gap = gap
      ..textDirection = textDirection;
  }
}

class _ReplyQuoteParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderReplyQuoteOverBody extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _ReplyQuoteParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _ReplyQuoteParentData> {
  double _gap;
  TextDirection _textDirection;

  _RenderReplyQuoteOverBody(this._gap, this._textDirection);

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

  RenderBox get _quote => firstChild!;
  RenderBox get _body => childAfter(firstChild!)!;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _ReplyQuoteParentData) {
      child.parentData = _ReplyQuoteParentData();
    }
  }

  /// The quote's lines don't wrap, so its natural width is its width on one
  /// line, and its height is the same at any width.
  double _widthFor(double bodyWidth, BoxConstraints constraints) =>
      constraints.constrainWidth(
        math.max(bodyWidth, _quote.getMaxIntrinsicWidth(double.infinity)),
      );

  @override
  void performLayout() {
    _body.layout(constraints.loosen(), parentUsesSize: true);
    final width = _widthFor(_body.size.width, constraints);
    _quote.layout(BoxConstraints.tightFor(width: width), parentUsesSize: true);
    size = constraints.constrain(
      Size(width, _quote.size.height + _gap + _body.size.height),
    );
    (_body.parentData! as _ReplyQuoteParentData).offset = Offset(
      switch (_textDirection) {
        TextDirection.ltr => 0,
        TextDirection.rtl => size.width - _body.size.width,
      },
      _quote.size.height + _gap,
    );
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final bodySize = _body.getDryLayout(constraints.loosen());
    final width = _widthFor(bodySize.width, constraints);
    final quoteSize = _quote.getDryLayout(
      BoxConstraints.tightFor(width: width),
    );
    return constraints.constrain(
      Size(width, quoteSize.height + _gap + bodySize.height),
    );
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      defaultComputeDistanceToFirstActualBaseline(baseline);

  @override
  double computeMinIntrinsicWidth(double height) => math.max(
    _quote.getMinIntrinsicWidth(double.infinity),
    _body.getMinIntrinsicWidth(double.infinity),
  );

  @override
  double computeMaxIntrinsicWidth(double height) => math.max(
    _quote.getMaxIntrinsicWidth(double.infinity),
    _body.getMaxIntrinsicWidth(double.infinity),
  );

  @override
  double computeMinIntrinsicHeight(double width) =>
      _quote.getMinIntrinsicHeight(width) +
      _gap +
      _body.getMinIntrinsicHeight(width);

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _quote.getMaxIntrinsicHeight(width) +
      _gap +
      _body.getMaxIntrinsicHeight(width);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
