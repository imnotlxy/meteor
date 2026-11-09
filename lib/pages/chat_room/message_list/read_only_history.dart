part of 'message_list.dart';

/// A room's messages, oldest first, in the chat's own bubbles, for reading a
/// room before joining it. Nothing in it acts on the room: there is no
/// menu, reaction, vote, reply or profile to open, only text to read and
/// links to follow.
class ReadOnlyMessageHistory extends StatelessWidget {
  final String roomId;
  final List<ChatMessage> messages;

  const ReadOnlyMessageHistory({
    super.key,
    required this.roomId,
    required this.messages,
  });

  @override
  Widget build(BuildContext context) {
    final chatFontScale = AppSettingsScope.of(context).chatFontScale;
    final textStyles = MessageTextStyles.fromContext(context, chatFontScale);
    final repliedTo = {
      for (final message in messages) ?message.eventId: message,
    };
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxBubbleWidth = constraints.maxWidth * 0.72;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (index, message) in messages.indexed)
              _ReadOnlyMessageRow(
                roomId: roomId,
                message: message,
                previous: index > 0 ? messages[index - 1] : null,
                next: index < messages.length - 1 ? messages[index + 1] : null,
                repliedToMessage: switch (message.replyToEventId) {
                  final eventId? => repliedTo[eventId],
                  null => null,
                },
                maxBubbleWidth: maxBubbleWidth,
                textStyles: textStyles,
                chatFontScale: chatFontScale,
              ),
          ],
        );
      },
    );
  }
}

class _ReadOnlyMessageRow extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final ChatMessage? previous;
  final ChatMessage? next;
  final ChatMessage? repliedToMessage;
  final double maxBubbleWidth;
  final MessageTextStyles textStyles;
  final double chatFontScale;

  const _ReadOnlyMessageRow({
    required this.roomId,
    required this.message,
    required this.previous,
    required this.next,
    required this.repliedToMessage,
    required this.maxBubbleWidth,
    required this.textStyles,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final previous = this.previous;
    final startsNewDay =
        previous == null ||
        !_isSameLocalDay(previous.timestamp, message.timestamp);
    final isFirstInGroup = MessageListState._breaksGroup(message, previous);
    final Widget row = switch (message.content) {
      CallContent(:final call) => MessageCallTile(
        roomId: roomId,
        message: message,
        call: call,
        textStyle: textStyles.systemStyle,
      ),
      _ when message.isSystem => _SystemTimelineEvent(
        message: message,
        textStyle: textStyles.systemStyle,
      ),
      _ => MessageBubble(
        roomId: roomId,
        message: message,
        maxBubbleWidth: maxBubbleWidth,
        textStyles: textStyles,
        chatFontScale: chatFontScale,
        showSenderName: isFirstInGroup,
        showAvatar: !message.isMe && isFirstInGroup,
        isFirstInGroup: isFirstInGroup,
        isLastInGroup: MessageListState._breaksGroup(message, next),
        repliedToMessage: repliedToMessage,
        replyDetails: message.replyDetails,
        readReceipts: const [],
        actions: const _ReadOnlyRowActions(),
        isReadOnly: true,
      ),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (startsNewDay)
          _DaySeparator(
            label: formatDaySeparatorLabel(
              message.timestamp,
              DateTime.now(),
              context.l10n,
            ),
            textStyle: textStyles.daySeparatorStyle,
          ),
        row,
      ],
    );
  }
}

/// Rows of a read-only history ask for nothing that changes the room, and
/// what they ask to open is not there before joining.
class _ReadOnlyRowActions implements MessageRowActions {
  const _ReadOnlyRowActions();

  @override
  bool get canOpenThreads => false;

  @override
  bool get canReplyPrivately => false;

  @override
  void openThread(String rootEventId) {}

  @override
  void openUserProfile(ChatMessage message) {}

  @override
  void openUserProfileByUserId(String userId) {}

  @override
  void mention(ChatMessage message) {}

  @override
  void openImage(ChatMessage message) {}

  @override
  void reply(ChatMessage message, {String? quotedText}) {}

  @override
  void jumpToEvent(String eventId) {}

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => false;

  @override
  bool isReactionTogglePending(String eventId, String key) => false;

  @override
  void toggleReaction(String eventId, String key, {String? shortcode}) {}

  @override
  ValueListenable<List<ChatMessageReaction>?> watchReactions(
    ChatMessage message,
  ) => ValueNotifier(message.reactions);

  @override
  ValueListenable<ChatPoll?> watchPoll(ChatMessage message) =>
      ValueNotifier(switch (message.content) {
        PollContent(:final poll) => poll,
        _ => null,
      });

  @override
  void votePoll(String pollEventId, List<String> answerIds) {}

  @override
  void endPoll(String pollEventId) {}

  @override
  Future<void> runMenuAction(
    ChatMessage message,
    MessageMenuAction action,
  ) async {}

  @override
  Future<void> resolveUnsentMessage(
    ChatMessage message,
    UnsentMessageAction action,
  ) async {}

  @override
  void finishDissolving(String messageId) {}
}
