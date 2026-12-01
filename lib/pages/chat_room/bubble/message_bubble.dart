/// A message's bubble with everything shown in and around it: content,
/// footer, reactions, read receipts, reply quote, send state, polls, calls,
/// edit history and thread summary.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/models/link_preview.dart';
import 'package:meteor/models/message_edit_history.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/room_member_profiles.dart';
import 'package:meteor/services/trackpad.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/anchored_context_menu.dart';
import 'package:meteor/widgets/anchored_overlay_layout.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/min_tap_target.dart';
import 'package:meteor/widgets/motion_presence.dart';
import 'package:meteor/widgets/motion_switcher.dart';
import 'package:meteor/widgets/mxc_image.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';
import 'package:meteor/widgets/relative_timestamp.dart';
import 'package:meteor/widgets/transfer_progress.dart';
import 'package:meteor_files/meteor_files.dart';
import 'package:meteor/pages/chat_room/chat_text_style.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/message_time.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/pages/chat_room/bubble/link_preview_card.dart';
import 'package:meteor/pages/chat_room/bubble/reaction_motion.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/viewport_visibility.dart';

part 'double_tap_reaction.dart';
part 'message_bubble_footer.dart';
part 'message_reactions.dart';
part 'message_reaction_senders.dart';
part 'message_read_receipts.dart';
part 'message_reply_preview.dart';
part 'message_send_state.dart';
part 'message_poll.dart';
part 'message_call.dart';
part 'message_edit_history.dart';
part 'thread_summary.dart';

/// Lets a message be dragged left and commits a reply past the threshold, by
/// finger or by swiping two fingers on a trackpad with the pointer over it.
///
/// A mouse is left out: dragging with it selects text, and the horizontal
/// drag's smaller slop would otherwise win the arena from the selection
/// whenever the pointer starts out slowly. The wheel never gets here, as it
/// sends scroll signals rather than the pan a drag is made of.
///
/// A trackpad swipe replies when it would move content left, which is the
/// direction Telegram Desktop goes by as well. That is not always the way the
/// fingers went: with natural scrolling off they go right.
///
/// The axis lock comes from the arena: this drag and the timeline's vertical
/// one compete for the whole gesture, see [_SwipeDragGestureRecognizer]. The
/// timeline's physics always accept scrolling, so that holds in a room too
/// short to scroll as well.
class SwipeToReply extends StatefulWidget {
  final bool enabled;
  final VoidCallback onReply;
  final Widget child;

  const SwipeToReply({
    super.key,
    required this.enabled,
    required this.onReply,
    required this.child,
  });

  @override
  State<SwipeToReply> createState() => _SwipeToReplyState();
}

class _SwipeToReplyState extends State<SwipeToReply>
    with TickerProviderStateMixin {
  static const double _replyThreshold = 64;
  static const double _maximumDrag = 2.5 * _replyThreshold;

  /// Past the threshold the message keeps up at first and then lags further
  /// and further behind, ending at about one and a half thresholds.
  static const double _overdragTightness = 16;

  /// Below the threshold by this much before reaching it counts again, so
  /// the feedback doesn't repeat while hovering around it.
  static const double _reachResetRatio = 0.95;

  /// A scroll covers far more pixels than the fingers travel. Telegram Desktop
  /// slows it to 0.2 and replies at 50; this asks for the same finger travel
  /// at [_replyThreshold].
  static const double _trackpadDragPerPan = 0.2 * _replyThreshold / 50;

  /// Telegram Desktop takes 2.5 pixels per unit of Wayland's scroll axis, where
  /// GDK and the embedder make that 5.3 pixels of pan. The result is calculated
  /// and still waits for tuning on a real trackpad.
  static const double _linuxTrackpadDragPerPan =
      _trackpadDragPerPan * 2.5 / 5.3;

  static final Set<PointerDeviceKind> _swipingDevices = {
    ...PointerDeviceKind.values,
  }..remove(PointerDeviceKind.mouse);

  static final Animatable<double> _reachBounce = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween<double>(
        begin: 1,
        end: 1.25,
      ).chain(CurveTween(curve: Curves.easeOut)),
      weight: 1,
    ),
    TweenSequenceItem(
      tween: Tween<double>(
        begin: 1.25,
        end: 1,
      ).chain(CurveTween(curve: Curves.easeIn)),
      weight: 1,
    ),
  ]);

  late final AnimationController _offset = AnimationController.unbounded(
    vsync: this,
  );
  late final AnimationController _reach = AnimationController(vsync: this);

  double _dragDistance = 0;
  bool _hasReachedThreshold = false;
  bool _isTrackpadDrag = false;

  double get _trackpadDragFactor =>
      defaultTargetPlatform == TargetPlatform.linux
      ? _linuxTrackpadDragPerPan
      : _trackpadDragPerPan;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      if (_reach.isAnimating) _reach.value = 1;
      if (_offset.isAnimating) _offset.value = 0;
    }
  }

  @override
  void dispose() {
    _offset.dispose();
    _reach.dispose();
    super.dispose();
  }

  void _handleDragStart(DragStartDetails details) {
    _offset.stop();
    _dragDistance = _offset.value;
    _hasReachedThreshold = false;
    _isTrackpadDrag = details.kind == PointerDeviceKind.trackpad;
  }

  /// A trackpad's pan is signed the way the content should move, whichever
  /// way the fingers went, so the message simply goes along with it.
  void _handleDragUpdate(DragUpdateDetails details) {
    final factor = _isTrackpadDrag ? _trackpadDragFactor : 1;
    _moveTo(_dragDistance - details.delta.dx * factor);
  }

  void _moveTo(double dragDistance) {
    _dragDistance = dragDistance.clamp(0.0, _maximumDrag);
    _offset.value = _offsetOfDrag(_dragDistance);
    if (!_hasReachedThreshold && _dragDistance >= _replyThreshold) {
      _hasReachedThreshold = true;
      _reach.duration = Motion.of(context).medium2;
      unawaited(_reach.forward(from: 0));
      unawaited(
        _isTrackpadDrag
            ? Trackpad.playAlignmentHaptic()
            : HapticFeedback.mediumImpact(),
      );
    } else if (_dragDistance < _replyThreshold * _reachResetRatio) {
      _hasReachedThreshold = false;
    }
  }

  static double _offsetOfDrag(double dragDistance) {
    if (dragDistance <= _replyThreshold) {
      return dragDistance;
    }
    final overdrag = dragDistance - _replyThreshold;
    return _replyThreshold +
        _overdragTightness * math.log(1 + overdrag / _overdragTightness);
  }

  void _handleDragEnd(DragEndDetails details) {
    final shouldReply = _dragDistance >= _replyThreshold;
    _settle();
    if (shouldReply) {
      widget.onReply();
    }
  }

  void _settle() {
    _dragDistance = 0;
    _hasReachedThreshold = false;
    _isTrackpadDrag = false;
    unawaited(
      _offset.animateTo(
        0,
        duration: Motion.of(context).short4,
        curve: Motion.inPlace,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) {
      return widget.child;
    }

    final gestureSettings = MediaQuery.maybeGestureSettingsOf(context);
    final multitouchDragStrategy = ScrollConfiguration.of(context)
        .getMultitouchDragStrategy(context);
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        _SwipeDragGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<_SwipeDragGestureRecognizer>(
              () => _SwipeDragGestureRecognizer(debugOwner: this),
              (recognizer) => recognizer
                ..onStart = _handleDragStart
                ..onUpdate = _handleDragUpdate
                ..onEnd = _handleDragEnd
                ..onCancel = _settle
                ..gestureSettings = gestureSettings
                ..multitouchDragStrategy = multitouchDragStrategy
                ..supportedDevices = _swipingDevices,
            ),
      },
      child: AnimatedBuilder(
        animation: Listenable.merge([_offset, _reach]),
        child: widget.child,
        builder: (context, child) => Stack(
          alignment: Alignment.centerRight,
          children: [
            if (_offset.value > 0)
              Positioned(
                right: 10,
                child: _SwipeReplyIndicator(
                  progress: (_offset.value / _replyThreshold)
                      .clamp(0.0, 1.0)
                      .toDouble(),
                  scale: _reach.isAnimating ? _reachBounce.evaluate(_reach) : 1,
                ),
              ),
            Transform.translate(
              offset: Offset(-_offset.value, 0),
              child: child,
            ),
          ],
        ),
      ),
    );
  }
}

/// A horizontal drag that leaves a trackpad pan to the timeline unless it runs
/// mostly sideways.
///
/// A trackpad's first event can be past the slop on both axes at once, and
/// the innermost recognizer would win that tie whichever way the fingers went.
class _SwipeDragGestureRecognizer extends HorizontalDragGestureRecognizer {
  _SwipeDragGestureRecognizer({super.debugOwner});

  Offset _pan = Offset.zero;

  @override
  bool isPointerPanZoomAllowed(PointerPanZoomStartEvent event) =>
      Trackpad.reportsGesturePhases && super.isPointerPanZoomAllowed(event);

  @override
  void addAllowedPointerPanZoom(PointerPanZoomStartEvent event) {
    _pan = Offset.zero;
    super.addAllowedPointerPanZoom(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerPanZoomUpdateEvent) {
      _pan = event.pan;
    }
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) =>
      super.hasSufficientGlobalDistanceToAccept(
        pointerDeviceKind,
        deviceTouchSlop,
      ) &&
      (pointerDeviceKind != PointerDeviceKind.trackpad ||
          _pan.dx.abs() > _pan.dy.abs());
}

/// The reply icon uncovered by a message being swiped aside, filled in once
/// letting go would reply.
class _SwipeReplyIndicator extends StatelessWidget {
  final double progress;
  final double scale;

  const _SwipeReplyIndicator({required this.progress, required this.scale});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final indicatorSize = 34.0 + progress * 4;
    return Opacity(
      opacity: progress,
      child: Transform.scale(
        scale: scale,
        child: Container(
          width: indicatorSize,
          height: indicatorSize,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: progress >= 1
                ? colorScheme.primary
                : colorScheme.surfaceContainerHighest,
          ),
          child: Icon(
            Icons.reply_rounded,
            size: 20,
            color: progress >= 1
                ? colorScheme.onPrimary
                : colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// What the rows of the message list ask of the page that shows them.
///
/// The page hands over one instance for its whole life, which reaches the
/// page's current state; actions that outlive their row, like a request the
/// user waits for, report back through the page's context, which stays
/// mounted.
abstract interface class MessageRowActions {
  /// False inside a thread view, which cannot nest threads.
  bool get canOpenThreads;

  /// False in a direct chat, which already is the private one.
  bool get canReplyPrivately;

  void openThread(String rootEventId);

  void openUserProfile(ChatMessage message);

  void openUserProfileByUserId(String userId);

  void mention(ChatMessage message);

  void openImage(ChatMessage message);

  /// With [quotedText], the part of the message the user selected, the
  /// reply starts with a quote of it.
  void reply(ChatMessage message, {String? quotedText});

  /// Scrolls to the replied-to event, loading it first when needed.
  void jumpToEvent(String eventId);

  /// Fetches the quote of the reply with this event id; `false` when the
  /// timeline does not hold the reply yet.
  Future<bool> fetchReplyDetails(String replyEventId);

  bool isReactionTogglePending(String eventId, String key);

  void toggleReaction(String eventId, String key, {String? shortcode});

  /// The reactions of [message] as the timeline changes; see
  /// [LiveMessagePart].
  ValueListenable<List<ChatMessageReaction>?> watchReactions(
    ChatMessage message,
  );

  /// The poll of [message] as the timeline changes; see [LiveMessagePart].
  ValueListenable<ChatPoll?> watchPoll(ChatMessage message);

  /// Sends the user's whole choice; an empty one withdraws their vote.
  void votePoll(String pollEventId, String answerId);

  void endPoll(String pollEventId);

  Future<void> runMenuAction(ChatMessage message, MessageMenuAction action);

  Future<void> resolveUnsentMessage(
    ChatMessage message,
    UnsentMessageAction action,
  );

  void finishDissolving(String messageId);
}

/// One message of the chat history: the bubble with its content, sender,
/// reactions, thread summary and read receipts. What the user does with it
/// goes to the page through [actions], since a row can be recycled while an
/// action it started is still running.
class MessageBubble extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final double maxBubbleWidth;
  final MessageTextStyles textStyles;
  final double chatFontScale;
  final bool showSenderName;
  final bool showAvatar;
  final bool isFirstInGroup;
  final bool isLastInGroup;
  final ChatMessage? repliedToMessage;

  /// Quoted when [repliedToMessage] isn't loaded.
  final ChatReplyDetails? replyDetails;
  final List<ReadReceiptUser> readReceipts;
  final MessageRowActions actions;

  /// Shows the message without anything that acts on it or on the room: no
  /// menu, reactions to toggle, votes or profiles to open.
  final bool isReadOnly;

  const MessageBubble({
    super.key,
    required this.roomId,
    required this.message,
    required this.maxBubbleWidth,
    required this.textStyles,
    required this.chatFontScale,
    required this.showSenderName,
    required this.showAvatar,
    required this.isFirstInGroup,
    required this.isLastInGroup,
    required this.repliedToMessage,
    required this.replyDetails,
    required this.readReceipts,
    required this.actions,
    this.isReadOnly = false,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMe = message.isMe;
    final threadSummary = message.threadSummary;
    final eventId = message.eventId;

    // Tertiary keeps it apart from own bubbles (primary) and from the
    // secondary container that selected rows sit on.
    final isHighlighted = message.isHighlighted && !isMe;
    final contentColorScheme = isHighlighted
        ? _highlightedBubbleColorScheme(colorScheme)
        : colorScheme;
    final bubbleColor = isMe
        ? colorScheme.primary
        : isHighlighted
        ? colorScheme.tertiaryContainer
        : colorScheme.surfaceContainerHigh;
    final mentionColors = isHighlighted
        ? MentionColors.highlighted(colorScheme)
        : MentionColors.regular(colorScheme);
    final linkColor = isMe ? null : contentColorScheme.primary;
    final baseBodyStyle = messageBodyStyleForMessage(
      message,
      isMe
          ? textStyles.outgoingBodyStyle
          : isHighlighted
          ? textStyles.incomingBodyStyle.copyWith(
              color: contentColorScheme.onSurface,
            )
          : textStyles.incomingBodyStyle,
    );
    final bodyStyle = switch (message.textKind) {
      ChatTextKind.text || ChatTextKind.emote => baseBodyStyle,
      ChatTextKind.notice => baseBodyStyle.copyWith(
        color: isMe
            ? colorScheme.onPrimary.withValues(alpha: 0.82)
            : contentColorScheme.onSurfaceVariant,
      ),
    };
    final bodyMaxWidth = (maxBubbleWidth - 28)
        .clamp(0, double.infinity)
        .toDouble();
    final hasReplyPreview = message.replyToEventId != null;
    final isImageOnly = MediaPreviewSize.isImageOnly(message);
    final isBareSticker = message.isSticker && isImageOnly;
    final imageMaxWidth = isImageOnly ? maxBubbleWidth : bodyMaxWidth;
    final imageSize = MediaPreviewSize.image(message, imageMaxWidth);
    final bubbleBody = message.bubbleBody(context.l10n);
    final bubbleFormattedBody = message.bubbleFormattedBody(context.l10n);
    final bubbleDocument = message.bubbleDocument(context.l10n);
    final isText = message.content is TextContent;
    final bundledPreviews = isText ? message.linkPreviews : null;
    final previewedUrl = isText
        ? previewableLinkOf(
            bubbleBody,
            bubbleFormattedBody,
            formattedDocument: bubbleDocument,
          )
        : null;
    const textInset = EdgeInsets.symmetric(
      horizontal: LinkPreviewCard.bubbleInset,
    );
    // A preview reaches the bubble's edges, so the text keeps its distance
    // from them by itself.
    final bubblePadding = isImageOnly
        ? EdgeInsets.zero
        : previewedUrl != null
        ? const EdgeInsets.symmetric(vertical: 10)
        : textInset.add(const EdgeInsets.symmetric(vertical: 10));
    Widget layOutContent(LinkPreview? preview, {bool loadsImage = false}) {
      // A card under the text takes the place the footer would share with
      // its last line.
      final footerInlinesWithBody =
          preview == null && MessageBubbleFooter.canInlineWithBody(message);
      final bodyTrailingInset = footerInlinesWithBody
          ? MessageBubbleFooter.measureWidth(
                  message: message,
                  style: textStyles.timestampStyle,
                  textScaler: MediaQuery.textScalerOf(context),
                ) +
                MessageBubbleFooter.inlineGap
          : null;
      final messageContent = switch (message.content) {
        ImageContent(:final image) ||
        StickerContent(:final image) => ImageMessageContent(
          roomId: roomId,
          message: message,
          image: image,
          imageSize: imageSize,
          imageBorderRadius: isImageOnly && !isBareSticker
              ? BorderRadius.zero
              : const BorderRadius.all(Radius.circular(12)),
          bodyStyle: bodyStyle,
          onOpenImage: actions.openImage,
          onMentionTap: actions.openUserProfileByUserId,
          mentionColors: mentionColors,
          linkColor: linkColor,
          bodyTrailingInset: bodyTrailingInset,
        ),
        final VideoContent content => VideoMessageContent(
          roomId: roomId,
          message: message,
          content: content,
          size: MediaPreviewSize.video(message, bodyMaxWidth),
          bodyStyle: bodyStyle,
          onMentionTap: actions.openUserProfileByUserId,
          mentionColors: mentionColors,
          linkColor: linkColor,
          bodyTrailingInset: bodyTrailingInset,
        ),
        AudioContent(:final audio) => AudioMessageContent(
          roomId: roomId,
          message: message,
          audio: audio,
          bodyStyle: bodyStyle,
          onMentionTap: actions.openUserProfileByUserId,
          mentionColors: mentionColors,
          linkColor: linkColor,
          bodyTrailingInset: bodyTrailingInset,
        ),
        FileContent(:final file) => FileMessageContent(
          roomId: roomId,
          message: message,
          file: file,
          bodyStyle: bodyStyle,
          onMentionTap: actions.openUserProfileByUserId,
          mentionColors: mentionColors,
          linkColor: linkColor,
          bodyTrailingInset: bodyTrailingInset,
        ),
        PollContent() => _PollMessageContent(
          message: message,
          chatFontScale: chatFontScale,
          onVote: switch (message.eventId) {
            final eventId? when !isReadOnly => (answerId) => actions.votePoll(
              eventId,
              answerId,
            ),
            _ => null,
          },
          onEndPoll: () {
            final eventId = message.eventId;
            if (eventId != null) {
              actions.endPoll(eventId);
            }
          },
          onShowVoters: (answerId) => _showPollVoters(
            context,
            roomId: roomId,
            poll: actions.watchPoll(message),
            initialAnswerId: answerId,
            onOpenProfile: actions.openUserProfileByUserId,
          ),
        ),
        TextContent() ||
        CallContent() ||
        RoomEventContent() ||
        RedactedContent() ||
        UndecryptableContent() => MessageText(
          text: bubbleBody,
          formattedText: bubbleFormattedBody,
          document: bubbleDocument,
          style: bodyStyle,
          onMentionTap: actions.openUserProfileByUserId,
          mentionColors: mentionColors,
          linkColor: linkColor,
          selectable: true,
          trailingInset: bodyTrailingInset,
          spoilerScope: textSpoilerScope(message),
          detailsScope: MessageDetailsScope.of(roomId, message),
          quotableMessageId: message.id,
        ),
      };
      final mainContent = hasReplyPreview
          ? _ReplyQuoteOverBody(
              gap: 8,
              textDirection: Directionality.of(context),
              quote: _BubbleReplyPreview(
                message: repliedToMessage,
                details: replyDetails,
                isMe: isMe,
                chatFontScale: chatFontScale,
                onTap: () {
                  final replyToEventId = message.replyToEventId;
                  if (replyToEventId != null) {
                    actions.jumpToEvent(replyToEventId);
                  }
                },
              ),
              body: messageContent,
            )
          : messageContent;
      final footer = MessageBubbleFooter(
        message: message,
        isMe: isMe,
        style: textStyles.timestampStyle,
        overlaysImage: isImageOnly,
        onShowEditHistory: message.hasEditHistory && !isReadOnly
            ? () => actions.runMenuAction(
                message,
                MessageMenuAction.viewEditHistory,
              )
            : null,
      );
      if (preview != null) {
        return _ContentWithTrailingFooter(
          gap: MessageBubbleFooter.topGap,
          textDirection: Directionality.of(context),
          children: [
            MessageWithLinkPreview(
              gap: 8,
              preferredWidth: math.min(
                maxBubbleWidth,
                LinkPreviewCard.preferredWidth + textInset.horizontal,
              ),
              textDirection: Directionality.of(context),
              content: Padding(padding: textInset, child: mainContent),
              preview: LinkPreviewCard(
                roomId: roomId,
                preview: preview,
                isMe: isMe,
                chatFontScale: chatFontScale,
                onOpen: () => openMessageLink(preview.url),
                loadsImage: loadsImage,
              ),
            ),
            Padding(padding: textInset, child: footer),
          ],
        );
      }
      final content = isImageOnly
          ? Stack(
              children: [
                mainContent,
                Positioned(right: 6, bottom: 6, child: footer),
              ],
            )
          : footerInlinesWithBody
          // The body text reserves [bodyTrailingInset] after its last
          // character, so the footer can sit in that gap on the last line or
          // on the extra line the paragraph wrapped it onto.
          ? Stack(
              children: [
                mainContent,
                PositionedDirectional(end: 0, bottom: 1, child: footer),
              ],
            )
          : _ContentWithTrailingFooter(
              gap: MessageBubbleFooter.topGap,
              textDirection: Directionality.of(context),
              children: [mainContent, footer],
            );
      return previewedUrl == null
          ? content
          : Padding(padding: textInset, child: content);
    }

    final bubbleContent = previewedUrl == null
        ? layOutContent(null)
        : MessageLinkPreview(
            url: previewedUrl,
            bundled: bundledPreviews,
            builder: (context, preview, loadsImage) =>
                layOutContent(preview, loadsImage: loadsImage),
          );
    final outerTopSpacing = isFirstInGroup ? 12.0 : 2.0;
    const avatarSlotWidth = 32.0;
    const avatarBubbleGap = 4.0;
    final senderLeftInset = avatarSlotWidth + avatarBubbleGap;

    return Padding(
      padding: EdgeInsets.only(top: outerTopSpacing),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: isMe
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        children: [
          if (!isMe)
            SizedBox(
              width: avatarSlotWidth,
              child: showAvatar
                  ? Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: IgnorePointer(
                        ignoring: isReadOnly,
                        child: _ParticipantAvatar(
                          key: ValueKey('open-profile-${message.senderId}'),
                          roomId: roomId,
                          name: message.senderName,
                          avatarUrl: message.senderAvatarUrl,
                          onTap: () => actions.openUserProfile(message),
                          onMention: () => actions.mention(message),
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          if (!isMe) const SizedBox(width: avatarBubbleGap),
          Flexible(
            child: Column(
              crossAxisAlignment: isMe
                  ? CrossAxisAlignment.end
                  : CrossAxisAlignment.start,
              children: [
                if (showSenderName && !isMe)
                  Padding(
                    padding: EdgeInsets.only(
                      left: showAvatar ? 0 : senderLeftInset,
                      bottom: 4,
                    ),
                    child: MessageText(
                      text: message.senderName,
                      style: textStyles.senderStyle,
                    ),
                  ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (message.sendState != null)
                      _SendStatusSlot(
                        state: message.sendState!,
                        onTapUnsent: () => _showUnsentMessageActions(context),
                      ),
                    Flexible(
                      child: Builder(
                        // A raw pointer listener rather than a secondary tap
                        // gesture: on desktop the selectable message text
                        // claims secondary taps in the gesture arena, so a
                        // right click there never reached the bubble.
                        builder: (bubbleContext) =>
                            NotificationListener<MessageMenuRequest>(
                              onNotification: (request) {
                                unawaited(
                                  _showContextMenu(
                                    bubbleContext,
                                    request.position,
                                  ),
                                );
                                return true;
                              },
                              child: Listener(
                                onPointerDown: (event) {
                                  if (event.buttons & kSecondaryButton != 0) {
                                    _showContextMenu(
                                      bubbleContext,
                                      event.position,
                                    );
                                  }
                                },
                                child: GestureDetector(
                                  onTap: message.unsentTransactionId != null
                                      ? () => _showUnsentMessageActions(context)
                                      : null,
                                  onLongPressStart: (details) =>
                                      _showContextMenu(
                                        bubbleContext,
                                        details.globalPosition,
                                      ),
                                  child: _DoubleTapReaction(
                                    canReactWith: _takesDoubleTapReaction,
                                    onReact: (emoji, _) =>
                                        _toggleReaction(emoji),
                                    child: ConstrainedBox(
                                      constraints: BoxConstraints(
                                        maxWidth: maxBubbleWidth,
                                      ),
                                      child: Container(
                                        padding: bubblePadding,
                                        decoration: isBareSticker
                                            ? null
                                            : BoxDecoration(
                                                color: bubbleColor,
                                                borderRadius: _bubbleRadius(),
                                              ),
                                        clipBehavior: isBareSticker
                                            ? Clip.none
                                            : Clip.antiAlias,
                                        // Inside the gesture detector, so menus
                                        // the bubble opens keep the page's
                                        // colours.
                                        child: isHighlighted
                                            ? Theme(
                                                data: Theme.of(context)
                                                    .copyWith(
                                                      colorScheme:
                                                          contentColorScheme,
                                                    ),
                                                child: bubbleContent,
                                              )
                                            : bubbleContent,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                      ),
                    ),
                  ],
                ),
                if (message.sendState != null &&
                    message.hasAttachment &&
                    message.transactionId != null)
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                    child: _UploadProgressCaption(
                      transactionId: message.transactionId!,
                    ),
                  ),
                if (message.showsSendFailure)
                  Padding(
                    padding: const EdgeInsets.only(top: 4, right: 2),
                    child: _SendFailedCaption(
                      failure: message.unsentFailure,
                      onTap: () => _showUnsentMessageActions(context),
                    ),
                  ),
                // Always there, and found by its key among the captions
                // that come and go, so the chips see their reactions change.
                ConstrainedBox(
                  key: const ValueKey('reactions'),
                  constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                  child: IgnorePointer(
                    ignoring: isReadOnly,
                    child: _MessageReactionChips(
                      roomId: roomId,
                      reactions: message.reactions,
                      chatFontScale: chatFontScale,
                      alignment: isMe ? WrapAlignment.end : WrapAlignment.start,
                      isReactionPending: _isReactionPending,
                      onReact: _toggleReaction,
                      onOpenProfile: actions.openUserProfileByUserId,
                      watchReactions: () => actions.watchReactions(message),
                    ),
                  ),
                ),
                if (threadSummary != null &&
                    actions.canOpenThreads &&
                    eventId != null)
                  Padding(
                    padding: const EdgeInsets.only(
                      top: ThreadSummaryPill.topGap,
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                      child: ThreadSummaryPill(
                        roomId: roomId,
                        rootEventId: eventId,
                        summary: threadSummary,
                        chatFontScale: chatFontScale,
                        onTap: () => actions.openThread(eventId),
                      ),
                    ),
                  ),
                // Readers move on from one message to the next: their
                // receipts leave the one and come in at the other, each
                // where it is, as both may not be on screen.
                MotionPresence(
                  enter: Motion.of(context).medium2,
                  exit: Motion.of(context).medium1,
                  enterCurve: Motion.inPlace,
                  exitCurve: Motion.inPlace,
                  transitionBuilder: _ReceiptTransition.new,
                  child: readReceipts.isEmpty
                      ? null
                      : Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: _ReadReceiptIndicator(
                            roomId: roomId,
                            readers: readReceipts,
                            onTap: () => _showReadReceipts(context),
                          ),
                        ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showUnsentMessageActions(BuildContext context) async {
    if (message.unsentTransactionId == null) {
      return;
    }
    String? reviewed;
    final action = await showModalBottomSheet<UnsentMessageAction>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => _UnsentMessageActionsSheet(
        failure: message.unsentFailure,
        isChange: message.unsentIsChange,
        onSelected: (action) => Navigator.of(sheetContext).pop(action),
        onReview: (userId) {
          reviewed = userId;
          Navigator.of(sheetContext).pop();
        },
      ),
    );
    if (reviewed case final userId?) {
      actions.openUserProfileByUserId(userId);
    } else if (action != null) {
      await actions.resolveUnsentMessage(message, action);
    }
  }

  Future<void> _showReadReceipts(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final maxHeight = MediaQuery.heightOf(sheetContext) * 0.6;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                  child: Text(
                    _directReadStatus(readReceipts, sheetContext.l10n) ??
                        sheetContext.l10n.messageReadBy(readReceipts.length),
                    style: Theme.of(sheetContext).textTheme.titleMedium,
                  ),
                ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: readReceipts.length,
                    itemBuilder: (context, index) {
                      final reader = readReceipts[index];
                      return ListTile(
                        leading: Avatar(
                          name: reader.displayName,
                          avatarUrl: reader.avatarUrl,
                          roomId: roomId,
                          radius: 18,
                        ),
                        title: Text(reader.displayName),
                        subtitle: reader.displayName == reader.userId
                            ? null
                            : Text(reader.userId),
                        onTap: () {
                          Navigator.of(sheetContext).pop();
                          actions.openUserProfileByUserId(reader.userId);
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    if (isReadOnly) {
      return;
    }
    // Read before the menu takes the focus, which clears the selection.
    final selectedText = MessageTextSelection.textIn(message.id);
    unawaited(HapticFeedback.mediumImpact());
    final bubble = MenuAnchorTracker.maybeOf(context);
    var choice = await _showCompactContextMenu(context, position);
    if (choice is MessageMenuMoreReactions) {
      if (!context.mounted) {
        return;
      }
      choice = await _showEmojiPickerContextMenu(
        context,
        position + (bubble?.shift ?? Offset.zero),
      );
    }
    switch (choice) {
      case null || MessageMenuMoreReactions():
        return;
      case MessageMenuReaction(:final key, :final shortcode):
        _toggleReaction(key, shortcode: shortcode);
      case MessageMenuActionChoice(action: MessageMenuAction.reply)
          when selectedText != null:
        actions.reply(message, quotedText: selectedText);
      case MessageMenuActionChoice(:final action):
        await actions.runMenuAction(message, action);
    }
  }

  /// The visible part of the bubble, kept clear of the scrim while the menu
  /// is open. Clipping to the timeline keeps a bubble scrolled half under the
  /// app bar from punching a hole through the bar.
  Rect _visibleBubbleRect(BuildContext context, RenderBox box) {
    final bubble = MenuAnchorTracker.globalRectOf(box);
    final viewport = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) {
      return bubble;
    }
    final visible = viewport.localToGlobal(Offset.zero) & viewport.size;
    if (visible.overlaps(bubble)) {
      return bubble.intersect(visible);
    }
    // Fully scrolled out: an empty rect on the nearest timeline edge keeps
    // the menu by the timeline without clearing a hole over unrelated UI.
    final edge = bubble.bottom <= visible.top ? visible.top : visible.bottom;
    return Rect.fromLTRB(bubble.left, edge, bubble.right, edge);
  }

  Future<MessageMenuChoice?> _showCompactContextMenu(
    BuildContext context,
    Offset position,
  ) {
    final l10n = context.l10n;
    final menuActions = MessageMenuActions.forMessage(
      message,
      canReplyInThread: actions.canOpenThreads,
      canTranscribe: MessageAudioTranscriptionRepository.isSupported,
      canReplyPrivately: actions.canReplyPrivately,
      canCopyImages: ImageClipboard.instance.isSupported,
      canViewSource:
          AppSettingsScope.maybeRead(context)?.developerOptionsEnabled ?? false,
    );
    AnchoredMenuAction<MessageMenuChoice> entry(MessageMenuAction action) {
      final (icon, label) = switch (action) {
        MessageMenuAction.reply => (
          Icons.reply_rounded,
          l10n.messageActionReply,
        ),
        MessageMenuAction.replyInThread => (
          Icons.forum_outlined,
          l10n.messageActionReplyInThread,
        ),
        MessageMenuAction.replyPrivately => (
          Icons.chat_outlined,
          l10n.messageActionReplyPrivately,
        ),
        MessageMenuAction.edit => (Icons.edit_outlined, l10n.edit),
        MessageMenuAction.copy => (Icons.copy_outlined, l10n.messageActionCopy),
        MessageMenuAction.saveImage => (
          Icons.download_outlined,
          l10n.messageActionSaveImage,
        ),
        MessageMenuAction.copyImage => (
          Icons.image_outlined,
          l10n.messageActionCopyImage,
        ),
        MessageMenuAction.copyLink => (
          Icons.link_rounded,
          l10n.messageActionCopyLink,
        ),
        MessageMenuAction.viewEditHistory => (
          Icons.history_rounded,
          l10n.messageEditHistory,
        ),
        MessageMenuAction.forward => (
          Icons.forward_outlined,
          l10n.messageActionForward,
        ),
        MessageMenuAction.addToMyStickers => (
          Icons.bookmark_add_outlined,
          l10n.messageActionAddToStickers,
        ),
        MessageMenuAction.transcribeAudio => (
          Icons.record_voice_over_outlined,
          l10n.messageActionTranscribe,
        ),
        MessageMenuAction.delete => (
          Icons.delete_outline,
          l10n.messageActionDelete,
        ),
        MessageMenuAction.selectText => (
          Icons.text_fields_rounded,
          l10n.messageActionSelectText,
        ),
        MessageMenuAction.select => (
          Icons.check_circle_outline,
          l10n.messageActionSelect,
        ),
        MessageMenuAction.pin => (
          Icons.push_pin_outlined,
          l10n.messageActionPin,
        ),
        MessageMenuAction.unpin => (
          Icons.push_pin_rounded,
          l10n.messageActionUnpin,
        ),
        MessageMenuAction.report => (
          Icons.flag_outlined,
          l10n.messageActionReport,
        ),
        MessageMenuAction.viewSource => (
          Icons.code_rounded,
          l10n.messageActionViewSource,
        ),
      };
      return AnchoredMenuAction<MessageMenuChoice>(
        value: MessageMenuActionChoice(action),
        icon: icon,
        label: label,
        destructive:
            action == MessageMenuAction.delete ||
            action == MessageMenuAction.report,
      );
    }

    final anchor = MenuAnchorTracker.maybeOf(
      context,
      rectOf: (box) => _visibleBubbleRect(context, box),
    );
    return showAnchoredContextMenu<MessageMenuChoice>(
      context: context,
      anchorRect:
          anchor?.initialRect ?? Rect.fromLTWH(position.dx, position.dy, 0, 0),
      anchor: anchor,
      alignEnd: message.isMe,
      reactionBar: message.eventId != null && !message.isSystem
          ? _QuickReactionMenuRow(
              skinTone:
                  AppSettingsScope.maybeRead(context)?.emojiSkinTone ??
                  EmojiSkinTone.none,
              isReactionPending: _isReactionPending,
            )
          : null,
      actions: menuActions.primary.map(entry).toList(),
      moreActions: menuActions.more.map(entry).toList(),
      moreLabel: l10n.messageActionMore,
    );
  }

  Future<MessageMenuChoice?> _showEmojiPickerContextMenu(
    BuildContext context,
    Offset position,
  ) {
    return showPopDialogMenu<MessageMenuChoice>(
      context: context,
      position: _menuPosition(position),
      anchor: context,
      constraints: const BoxConstraints(minWidth: 336, maxWidth: 420),
      padding: EdgeInsets.zero,
      items: [
        _PlainPopupMenuEntry(
          height: 460,
          padding: EdgeInsets.zero,
          child: _EmojiPickerMenu(
            roomId: roomId,
            isReactionPending: _isReactionPending,
          ),
        ),
      ],
    );
  }

  RelativeRect _menuPosition(Offset position) {
    return RelativeRect.fromLTRB(
      position.dx,
      position.dy,
      position.dx,
      position.dy,
    );
  }

  /// Whether tapping the bubble twice could toggle the emoji: not on a
  /// message that is not on the server yet or has a change to resolve, which
  /// a tap opens the choices for, nor on one that takes no reactions. Taking
  /// the own reaction back needs no leave to react.
  bool _takesDoubleTapReaction(String emoji) =>
      !isReadOnly &&
      message.eventId != null &&
      !message.isSystem &&
      message.unsentTransactionId == null &&
      (message.canReact ||
          message.reactions.any(
            (reaction) => reaction.isMe && reaction.key == emoji,
          ));

  /// Answers whether the toggle was asked for.
  bool _toggleReaction(String key, {String? shortcode}) {
    final eventId = message.eventId;
    if (eventId == null || message.isSystem || _isReactionPending(key)) {
      return false;
    }
    actions.toggleReaction(eventId, key.trim(), shortcode: shortcode);
    return true;
  }

  bool _isReactionPending(String emoji) {
    final eventId = message.eventId;
    if (eventId == null) {
      return false;
    }
    return actions.isReactionTogglePending(eventId, emoji);
  }

  BorderRadius _bubbleRadius() {
    const radius = Radius.circular(18);
    return const BorderRadius.all(radius);
  }
}

class _PlainPopupMenuEntry extends PopupMenuEntry<MessageMenuChoice> {
  @override
  final double height;
  final EdgeInsetsGeometry padding;
  final Widget child;

  const _PlainPopupMenuEntry({
    required this.height,
    required this.child,
    this.padding = EdgeInsets.zero,
  });

  @override
  bool represents(Object? value) => false;

  @override
  State<_PlainPopupMenuEntry> createState() => _PlainPopupMenuEntryState();
}

class _PlainPopupMenuEntryState extends State<_PlainPopupMenuEntry> {
  @override
  Widget build(BuildContext context) {
    return Padding(padding: widget.padding, child: widget.child);
  }
}

class DeleteMessageDialog extends StatelessWidget {
  final int count;

  const DeleteMessageDialog({super.key, this.count = 1});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.messageDeleteTitle(count)),
      content: Text(l10n.messageDeleteExplanation(count)),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l10n.delete),
        ),
      ],
    );
  }
}

class _ParticipantAvatar extends StatelessWidget {
  final String roomId;
  final String name;
  final String? avatarUrl;
  final VoidCallback onTap;
  final VoidCallback onMention;

  const _ParticipantAvatar({
    super.key,
    required this.roomId,
    required this.name,
    required this.avatarUrl,
    required this.onTap,
    required this.onMention,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: context.l10n.messageOpenProfileOf(name),
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          onLongPress: onMention,
          onSecondaryTapDown: (details) =>
              _showAvatarContextMenu(context, details.globalPosition),
          child: Padding(
            padding: const EdgeInsets.all(2),
            child: Avatar(
              name: name,
              avatarUrl: avatarUrl,
              roomId: roomId,
              radius: 14,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showAvatarContextMenu(
    BuildContext context,
    Offset position,
  ) async {
    final action = await showPopDialogMenu<_AvatarAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        PopDialogMenuItem(
          value: _AvatarAction.profile,
          icon: Icons.person_outline_rounded,
          label: context.l10n.messageAvatarProfile,
        ),
        PopDialogMenuItem(
          value: _AvatarAction.mention,
          icon: Icons.alternate_email_rounded,
          label: context.l10n.messageAvatarMention,
        ),
      ],
    );
    if (action == _AvatarAction.profile) {
      onTap();
    } else if (action == _AvatarAction.mention) {
      onMention();
    }
  }
}

enum _AvatarAction { profile, mention }

/// The colours a highlighted incoming bubble gives its content: the roles
/// incoming content is drawn with (surface text, primary accents, primary
/// containers) moved onto the tertiary container, so quotes, captions, files,
/// polls and timestamps keep their contrast without knowing about highlights.
ColorScheme _highlightedBubbleColorScheme(ColorScheme colorScheme) {
  final foreground = colorScheme.onTertiaryContainer;
  return colorScheme.copyWith(
    primary: colorScheme.tertiary,
    onPrimary: colorScheme.onTertiary,
    primaryContainer: foreground.withValues(alpha: 0.12),
    onPrimaryContainer: foreground,
    onSurface: foreground,
    onSurfaceVariant: foreground.withValues(alpha: 0.78),
    outlineVariant: foreground.withValues(alpha: 0.24),
  );
}
