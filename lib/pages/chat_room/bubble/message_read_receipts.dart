part of 'message_bubble.dart';

/// "Read at 12:03" for the only other member of a direct chat, with the day
/// in front unless they read it today; plain "Read" when their receipt has
/// no time.
String readReceiptStatus(
  DateTime? readAt,
  DateTime now,
  AppLocalizations l10n,
) {
  if (readAt == null) {
    return l10n.messageReadNoTime;
  }
  return l10n.messageReadAt(formatReadReceiptTime(readAt, now, l10n));
}

/// Formats when a message was read, relative to [now].
String formatReadReceiptTime(
  DateTime readAt,
  DateTime now,
  AppLocalizations l10n,
) {
  final local = readAt.toLocal();
  final time = formatMessageTime(local);
  final day = DateTime(local.year, local.month, local.day);
  final today = DateTime(now.year, now.month, now.day);
  final daysAgo = today.difference(day).inDays;
  final locale = l10n.localeName;
  if (daysAgo == 0) return time;
  if (daysAgo == 1) return '${l10n.yesterday} $time';
  if (local.year == today.year) {
    return '${DateFormat.MMMd(locale).format(local)} $time';
  }
  return '${DateFormat.yMMMd(locale).format(local)} $time';
}

/// The read status the indicator spells out, or null outside a one-to-one
/// chat, where it only names the readers.
String? _directReadStatus(
  List<ReadReceiptUser> readers,
  AppLocalizations l10n,
) {
  if (readers.length != 1 || !readers.single.isSoleOtherMember) {
    return null;
  }
  return readReceiptStatus(readers.single.readAt, DateTime.now(), l10n);
}

class _ReadReceiptIndicator extends StatefulWidget {
  static const double _avatarDiameter = 18;
  static const double _avatarOverlap = 5;
  static const int _visibleAvatarCount = 3;

  final String roomId;
  final List<ReadReceiptUser> readers;
  final VoidCallback onTap;

  const _ReadReceiptIndicator({
    required this.roomId,
    required this.readers,
    required this.onTap,
  });

  @override
  State<_ReadReceiptIndicator> createState() => _ReadReceiptIndicatorState();
}

class _ReadReceiptIndicatorState extends State<_ReadReceiptIndicator> {
  /// Who read up to here while it was shown, so that only those who come
  /// later come in with motion, and not every reader of a message that
  /// scrolls into view.
  late final Set<String> _shownReaders;

  /// Who came since the readers changed last.
  Set<String> _arrivals = const {};

  /// Avatars that no longer show here, e.g. as their reader read on, and
  /// shrink and fade out where they were rather than vanish.
  final Map<String, ({ReadReceiptUser reader, double start})> _departures = {};

  static Set<String> _userIdsOf(List<ReadReceiptUser> readers) => {
    for (final reader in readers) reader.userId,
  };

  @override
  void initState() {
    super.initState();
    _shownReaders = _userIdsOf(widget.readers);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      _departures.clear();
    }
  }

  @override
  void didUpdateWidget(_ReadReceiptIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.readers, widget.readers)) {
      _arrivals = _userIdsOf(widget.readers).difference(_shownReaders);
      _shownReaders.addAll(_arrivals);
      _noteDepartures(oldWidget.readers);
    }
  }

  void _noteDepartures(List<ReadReceiptUser> before) {
    final shown = _userIdsOf(_visibleOf(widget.readers));
    _departures.removeWhere((userId, _) => shown.contains(userId));
    if (Motion.of(context).isReduced) {
      _departures.clear();
      return;
    }
    final shownBefore = _visibleOf(before);
    for (var index = 0; index < shownBefore.length; index++) {
      final reader = shownBefore[index];
      if (!shown.contains(reader.userId)) {
        _departures[reader.userId] = (
          reader: reader,
          start: index * _avatarStep,
        );
      }
    }
  }

  static const double _avatarStep =
      _ReadReceiptIndicator._avatarDiameter -
      _ReadReceiptIndicator._avatarOverlap;

  static List<ReadReceiptUser> _visibleOf(List<ReadReceiptUser> readers) =>
      readers.take(_ReadReceiptIndicator._visibleAvatarCount).toList();

  Widget _avatarOf(ReadReceiptUser reader, ColorScheme colorScheme) =>
      DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: colorScheme.surface, width: 1),
        ),
        child: Avatar(
          name: reader.displayName,
          avatarUrl: reader.avatarUrl,
          roomId: widget.roomId,
          radius: 8,
        ),
      );

  @override
  Widget build(BuildContext context) {
    const avatarDiameter = _ReadReceiptIndicator._avatarDiameter;
    const avatarStep = avatarDiameter - _ReadReceiptIndicator._avatarOverlap;
    final readers = widget.readers;
    final colorScheme = Theme.of(context).colorScheme;
    final motion = Motion.of(context);
    final visibleCount = math.min(
      readers.length,
      _ReadReceiptIndicator._visibleAvatarCount,
    );
    final hiddenCount = readers.length - visibleCount;
    final stackWidth =
        avatarDiameter + math.max(0, visibleCount - 1) * avatarStep;
    final l10n = context.l10n;
    final directStatus = _directReadStatus(readers, l10n);
    return Semantics(
      button: true,
      label: directStatus == null
          ? l10n.messageReadIndicator(readers.length)
          : l10n.messageReadDirectIndicator(directStatus),
      child: Tooltip(
        // The label above already spells out the read time.
        excludeFromSemantics: directStatus != null,
        message:
            directStatus ??
            readers.map((reader) => reader.displayName).join(', '),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: widget.onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 20),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: stackWidth,
                  height: avatarDiameter,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      for (final MapEntry(key: userId, value: departure)
                          in _departures.entries)
                        PositionedDirectional(
                          key: ValueKey(('departing', userId)),
                          start: departure.start,
                          child: _DepartingReceipt(
                            duration: motion.medium1,
                            onGone: () =>
                                setState(() => _departures.remove(userId)),
                            child: _avatarOf(departure.reader, colorScheme),
                          ),
                        ),
                      for (var index = 0; index < visibleCount; index++)
                        _ReceiptAvatarSlot(
                          key: ValueKey(readers[index].userId),
                          start: index * avatarStep,
                          duration: motion.medium1,
                          child: MotionPresence(
                            enter: motion.medium2,
                            exit: motion.medium1,
                            enterCurve: Motion.inPlace,
                            exitCurve: Motion.inPlace,
                            transitionBuilder: _ReceiptTransition.new,
                            appears: _arrivals.contains(readers[index].userId),
                            child: _avatarOf(readers[index], colorScheme),
                          ),
                        ),
                    ],
                  ),
                ),
                if (hiddenCount > 0) ...[
                  const SizedBox(width: 2),
                  _HiddenReadersCount(
                    count: hiddenCount,
                    minExtent: avatarDiameter,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Places a receipt avatar [start] from the start of the stack, and slides
/// it there when the readers before it change. It holds an animation only
/// while it slides.
class _ReceiptAvatarSlot extends StatefulWidget {
  final double start;

  /// A step of [Motion], so it is zero under reduced motion.
  final Duration duration;
  final Widget child;

  const _ReceiptAvatarSlot({
    super.key,
    required this.start,
    required this.duration,
    required this.child,
  });

  @override
  State<_ReceiptAvatarSlot> createState() => _ReceiptAvatarSlotState();
}

class _ReceiptAvatarSlotState extends State<_ReceiptAvatarSlot>
    with TickerProviderStateMixin {
  AnimationController? _controller;
  Animation<double>? _start;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      _release();
    }
  }

  @override
  void didUpdateWidget(_ReceiptAvatarSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.start == widget.start) {
      return;
    }
    final from = _start?.value ?? oldWidget.start;
    _release();
    if (widget.duration == Duration.zero) {
      return;
    }
    final controller = AnimationController(
      vsync: this,
      duration: widget.duration,
    )..addStatusListener(_onStatusChanged);
    _start = controller.drive(
      Tween<double>(
        begin: from,
        end: widget.start,
      ).chain(CurveTween(curve: Motion.inPlace)),
    );
    _controller = controller..forward();
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isCompleted) {
      setState(_release);
    }
  }

  void _release() {
    _controller?.dispose();
    _controller = null;
    _start = null;
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // One shape at rest and in motion, so the avatar keeps its state.
    return AnimatedBuilder(
      animation: _start ?? kAlwaysCompleteAnimation,
      builder: (context, child) => PositionedDirectional(
        start: _start?.value ?? widget.start,
        child: child!,
      ),
      child: widget.child,
    );
  }
}

/// A receipt avatar whose reader no longer shows at this message: it
/// shrinks and fades out where it was, out of reach meanwhile, and tells
/// [onGone] once it is gone. It only lives while it leaves.
class _DepartingReceipt extends StatefulWidget {
  /// A step of [Motion], never zero: under reduced motion the indicator
  /// lets nothing depart.
  final Duration duration;
  final VoidCallback onGone;
  final Widget child;

  const _DepartingReceipt({
    required this.duration,
    required this.onGone,
    required this.child,
  });

  @override
  State<_DepartingReceipt> createState() => _DepartingReceiptState();
}

class _DepartingReceiptState extends State<_DepartingReceipt>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
    value: 1,
  )..addStatusListener(_onStatusChanged);
  late final CurvedAnimation _shown = CurvedAnimation(
    parent: _controller,
    curve: Motion.inPlace.flipped,
  );

  @override
  void initState() {
    super.initState();
    _controller.reverse();
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isDismissed && mounted) {
      widget.onGone();
    }
  }

  @override
  void dispose() {
    _shown.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _ReceiptTransition(
    _shown,
    ExcludeSemantics(child: IgnorePointer(child: widget.child)),
  );
}

/// How read receipts come and go, as [shown] runs from 0 for not there to 1.
///
/// Readers read on to newer messages, which are further down, so a receipt
/// drops into its row from above as it comes and sinks on downwards as it
/// leaves, and grows from or shrinks to a dot meanwhile. It is opaque for
/// most of the way and only fades near the hidden end, so the move is seen
/// rather than played out while it is all but transparent. Both ways take
/// [Motion.inPlace]: a reader changes where they are rather than coming or
/// going, so the receipt that leaves one message and the one that comes at
/// the next move together.
class _ReceiptTransition extends AnimatedWidget {
  /// How large a receipt is, relative to its size, while it is not there.
  static const double hiddenScale = 0.3;

  /// How far a receipt is above its place before it comes, and below it
  /// once it went.
  static const double drop = 10;

  /// The part of the way, at its hidden end, over which a receipt fades.
  static const double fadingPart = 0.35;

  const _ReceiptTransition(Animation<double> shown, this.child)
    : super(listenable: shown);

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final shown = listenable as Animation<double>;
    final hidden = 1 - shown.value;
    final isLeaving = shown.status.isDismissed || shown.status == .reverse;
    return Transform.translate(
      offset: Offset(0, (isLeaving ? drop : -drop) * hidden),
      child: Transform.scale(
        scale: 1 - (1 - hiddenScale) * hidden,
        child: Opacity(
          opacity: (shown.value / fadingPart).clamp(0, 1),
          child: child,
        ),
      ),
    );
  }
}

/// The "+N" pill after the avatars, which grows with the count and the text
/// scale instead of squeezing the number into an avatar-sized circle.
class _HiddenReadersCount extends StatelessWidget {
  final int count;
  final double minExtent;

  const _HiddenReadersCount({required this.count, required this.minExtent});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Container(
      constraints: BoxConstraints(minWidth: minExtent, minHeight: minExtent),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: colorScheme.surfaceContainerHighest,
        shape: const StadiumBorder(),
      ),
      child: Text(
        '+$count',
        style: theme.textTheme.labelSmall?.copyWith(
          color: colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

class ReadReceiptUser {
  final String userId;
  final String displayName;
  final String? avatarUrl;

  /// Set when the reader is the only other member of the room, the one case
  /// where the indicator tells when the message was read.
  final bool isSoleOtherMember;

  /// When their receipt says they read it; null if the receipt has no time.
  final DateTime? readAt;

  const ReadReceiptUser({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
    this.isSoleOtherMember = false,
    this.readAt,
  });
}
