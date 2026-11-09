part of 'chat_room_page.dart';

/// The timeline item of one call: how it went, who started it, when, for how
/// long and with whom. The last call of the room asks the hub whether it
/// still goes on, and while it does offers to join it or to hang up, through
/// the call center when signed in, so that the call screen and media follow.
class MessageCallTile extends StatefulWidget {
  final String roomId;
  final ChatMessage message;
  final ChatCall call;
  final TextStyle textStyle;

  const MessageCallTile({
    super.key,
    required this.roomId,
    required this.message,
    required this.call,
    required this.textStyle,
  });

  static const double iconSize = 36;
  static const double verticalMargin = 6;
  static const double padding = 10;
  static const double maxWidth = 360;

  @override
  State<MessageCallTile> createState() => _MessageCallTileState();
}

class _MessageCallTileState extends State<MessageCallTile> {
  CallSession? _session;
  StreamSubscription<CallSession>? _sessionChanges;
  bool _isBusy = false;

  @override
  void initState() {
    super.initState();
    _followSession();
  }

  @override
  void didUpdateWidget(MessageCallTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.call.isOpen != widget.call.isOpen ||
        oldWidget.roomId != widget.roomId) {
      _sessionChanges?.cancel();
      _sessionChanges = null;
      _session = null;
      _followSession();
    }
  }

  @override
  void dispose() {
    _sessionChanges?.cancel();
    super.dispose();
  }

  void _followSession() {
    if (!widget.call.isOpen) return;
    final roomId = widget.roomId;
    _sessionChanges = HubEvents.callSession
        .where((session) => session.roomId == roomId)
        .listen(_onSession);
    Hub.callSession(roomId).then(_onSession, onError: (Object _) {});
  }

  void _onSession(CallSession session) {
    if (!mounted || session.roomId != widget.roomId) return;
    setState(() => _session = session);
  }

  bool get _isOngoing =>
      widget.call.isOpen && (_session?.participants.isNotEmpty ?? false);

  bool get _isOwnDeviceIn => switch (_session?.own.state) {
    OwnCallState.joining || OwnCallState.joined => true,
    _ => false,
  };

  Future<void> _join() async {
    final scope = CallScope.maybeOf(context);
    if (scope != null) {
      unawaited(scope.center.call(widget.roomId));
      scope.showCallScreen();
      return;
    }
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _isBusy = true);
    try {
      await Hub.joinCall(widget.roomId, widget.call.intent ?? CallIntent.audio);
    } on HubException catch (error) {
      showHubErrorSnackBarOn(
        messenger,
        l10n.callTileJoinFailed,
        error,
        kind: ErrorVisibility.essential,
      );
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _hangUp() async {
    final center = CallScope.maybeOf(context)?.center;
    if (center?.active?.roomId == widget.roomId) {
      await center!.hangUp();
      return;
    }
    setState(() => _isBusy = true);
    try {
      await Hub.leaveCall(widget.roomId);
    } on HubException {
      // The membership stays and the live session keeps showing the call.
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final call = widget.call;
    final isOngoing = _isOngoing;
    final isBad = !isOngoing && _isMissedOrDeclined(call.outcome);
    final titleStyle = widget.textStyle.copyWith(
      color: isBad ? colorScheme.error : colorScheme.onSurface,
      fontWeight: FontWeight.w600,
    );
    final detailStyle = widget.textStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
    );
    final details = callTileDetails(
      l10n,
      message: widget.message,
      call: call,
      isOngoing: isOngoing,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: 16,
        vertical: MessageCallTile.verticalMargin,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MessageCallTile.maxWidth),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Padding(
              padding: const EdgeInsets.all(MessageCallTile.padding),
              child: Row(
                children: [
                  _CallTileIcon(call: call, isOngoing: isOngoing, isBad: isBad),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          call.describe(l10n, isOngoing: isOngoing),
                          style: titleStyle,
                        ),
                        for (final line in details)
                          Text(line, style: detailStyle),
                      ],
                    ),
                  ),
                  if (isOngoing) ...[
                    const SizedBox(width: 8),
                    _isOwnDeviceIn
                        ? FilledButton.tonal(
                            onPressed: _isBusy ? null : _hangUp,
                            style: FilledButton.styleFrom(
                              backgroundColor: colorScheme.errorContainer,
                              foregroundColor: colorScheme.onErrorContainer,
                            ),
                            child: Text(l10n.callTileHangUp),
                          )
                        : FilledButton(
                            onPressed: _isBusy ? null : _join,
                            child: Text(l10n.callTileJoin),
                          ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

bool _isMissedOrDeclined(ChatCallOutcome outcome) => switch (outcome) {
  ChatCallOutcome.missed ||
  ChatCallOutcome.declined ||
  ChatCallOutcome.declinedByOthers => true,
  ChatCallOutcome.ended || ChatCallOutcome.noAnswer => false,
};

/// The lines under the title of a call tile; the history extent estimate
/// measures the same lines. Only a call someone answered has a duration: for
/// the others it would be how long it rang.
List<String> callTileDetails(
  AppLocalizations l10n, {
  required ChatMessage message,
  required ChatCall call,
  bool isOngoing = false,
}) {
  final duration = call.duration;
  final facts = [
    l10n.callTileStartedBy(message.isMe ? 'you' : 'other', message.senderName),
    formatMessageTime(call.startedAt),
    if (duration != null && !isOngoing && call.outcome == ChatCallOutcome.ended)
      formatCallDuration(duration),
  ];
  String names(List<ChatCallParticipant> people) => people
      .map((person) => person.isMe ? l10n.callTileYou : person.name)
      .join(l10n.callTileNameSeparator);
  final others = call.participants.where(
    (participant) => participant.userId != message.senderId,
  );
  return [
    facts.join(l10n.callTileFactSeparator),
    if (others.isNotEmpty) l10n.callTileParticipants(names(others.toList())),
    if (call.outcome == ChatCallOutcome.declinedByOthers &&
        call.decliners.isNotEmpty)
      l10n.callTileDeclinedBy(names(call.decliners)),
  ];
}

/// `m:ss`, or `h:mm:ss` from an hour on.
String formatCallDuration(Duration duration) {
  final seconds = duration.inSeconds.clamp(0, 1 << 31);
  final hours = seconds ~/ 3600;
  final minutes = seconds ~/ 60 % 60;
  final rest = _twoDigits(seconds % 60);
  return hours > 0 ? '$hours:${_twoDigits(minutes)}:$rest' : '$minutes:$rest';
}

class _CallTileIcon extends StatelessWidget {
  final ChatCall call;
  final bool isOngoing;
  final bool isBad;

  const _CallTileIcon({
    required this.call,
    required this.isOngoing,
    required this.isBad,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final (background, foreground) = isOngoing
        ? (colorScheme.primaryContainer, colorScheme.onPrimaryContainer)
        : isBad
        ? (colorScheme.errorContainer, colorScheme.onErrorContainer)
        : (colorScheme.secondaryContainer, colorScheme.onSecondaryContainer);
    final icon = switch (call.outcome) {
      _ when isOngoing =>
        call.isVideo ? Icons.videocam_rounded : Icons.call_rounded,
      ChatCallOutcome.missed => Icons.call_missed_rounded,
      ChatCallOutcome.declined ||
      ChatCallOutcome.declinedByOthers => Icons.call_end_rounded,
      _ when call.isVideo => Icons.videocam_rounded,
      _ when call.isOutgoing => Icons.call_made_rounded,
      _ => Icons.call_received_rounded,
    };
    return SizedBox.square(
      dimension: MessageCallTile.iconSize,
      child: DecoratedBox(
        decoration: BoxDecoration(color: background, shape: BoxShape.circle),
        child: Icon(icon, size: 20, color: foreground),
      ),
    );
  }
}
