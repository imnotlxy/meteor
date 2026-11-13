part of 'compose_bar.dart';

String pendingVoicePlaybackKey(String path) => 'pending-voice|$path';

/// How far a press has to slide to cancel or lock a recording. Touch slop
/// only separates a slide from a shaky press; four of them are half again the
/// 48 wide button, so the finger has clearly left it before anything is
/// decided, and a thumb rolling while its owner talks stays well inside. This
/// is Flutter's slop rather than the platform's, whose 8 on Android would end
/// inside the button.
const double _voiceSlideDistance = kTouchSlop * 4;

/// The composer's view of the voice recording: what state it is in and what
/// can be done about it.
class VoiceComposer {
  /// Changes each time the composer swaps what it shows, for keys that tell
  /// one showing from the next.
  final int contentSwap;
  final VoiceRecordingStage stage;
  final PendingVoiceRecording? pending;
  final ValueNotifier<Offset> slide;
  final Duration Function() elapsed;
  final Future<void> Function({required bool locked}) onStart;
  final Future<void> Function({bool discard}) onFinish;
  final VoidCallback onLock;
  final VoidCallback onResume;
  final VoidCallback onClearPending;

  const VoiceComposer({
    required this.contentSwap,
    required this.stage,
    required this.pending,
    required this.slide,
    required this.elapsed,
    required this.onStart,
    required this.onFinish,
    required this.onLock,
    required this.onResume,
    required this.onClearPending,
  });

  bool get isRecording => stage != VoiceRecordingStage.idle;
  bool get isLocked => stage == VoiceRecordingStage.locked;
  bool get isBusy => isRecording || pending != null;
}

/// Escape cancels and Enter sends while the composer holds a recording
/// instead of the text field. Focus moves here for that; Enter on one of the
/// buttons further down still presses that button.
class _VoiceRecordingKeys extends StatefulWidget {
  final bool isActive;
  final VoidCallback onCancel;
  final VoidCallback onSend;
  final Widget child;

  const _VoiceRecordingKeys({
    required this.isActive,
    required this.onCancel,
    required this.onSend,
    required this.child,
  });

  @override
  State<_VoiceRecordingKeys> createState() => _VoiceRecordingKeysState();
}

class _VoiceRecordingKeysState extends State<_VoiceRecordingKeys> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'voice recording');

  @override
  void initState() {
    super.initState();
    if (widget.isActive) {
      _takeFocusAfterBuild();
    }
  }

  @override
  void didUpdateWidget(_VoiceRecordingKeys oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isActive && !oldWidget.isActive) {
      _takeFocusAfterBuild();
    }
  }

  void _takeFocusAfterBuild() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.isActive) {
        _focusNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.isActive || event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      widget.onCancel();
      return KeyEventResult.handled;
    }
    final isEnter =
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
    if (isEnter && node.hasPrimaryFocus) {
      widget.onSend();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _focusNode,
      canRequestFocus: widget.isActive,
      skipTraversal: true,
      onKeyEvent: _onKeyEvent,
      child: widget.child,
    );
  }
}

class _RecordingVoicePanel extends StatelessWidget {
  final VoiceComposer voice;
  final double chatFontScale;

  const _RecordingVoicePanel({
    super.key,
    required this.voice,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      child: Row(
        children: [
          Icon(Icons.fiber_manual_record_rounded, color: colorScheme.error),
          const SizedBox(width: 10),
          _RecordingElapsedTime(
            elapsed: voice.elapsed,
            style: scaledChatTextStyleOrNull(
              Theme.of(context).textTheme.bodyLarge?.copyWith(
                color: colorScheme.onSurface,
                fontWeight: FontWeight.w600,
                height: 1.3,
                fontFeatures: const [ui.FontFeature.tabularFigures()],
              ),
              chatFontScale,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: voice.stage == VoiceRecordingStage.holding
                ? _VoiceSlideToCancelHint(slide: voice.slide)
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

/// The time recorded so far, ticking on its own so that the page around it
/// does not rebuild with it.
class _RecordingElapsedTime extends StatefulWidget {
  final Duration Function() elapsed;
  final TextStyle? style;

  const _RecordingElapsedTime({required this.elapsed, required this.style});

  @override
  State<_RecordingElapsedTime> createState() => _RecordingElapsedTimeState();
}

class _RecordingElapsedTimeState extends State<_RecordingElapsedTime> {
  late final Timer _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _ticker.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: context.l10n.composeRecording,
      child: Text(formatMediaDuration(widget.elapsed()), style: widget.style),
    );
  }
}

/// Crosses the free space beside the timer as the finger slides, fading out
/// by the time the finger reaches the cancelling distance, because the button
/// then sits where this text would be.
class _VoiceSlideToCancelHint extends StatelessWidget {
  final ValueListenable<Offset> slide;

  const _VoiceSlideToCancelHint({required this.slide});

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;

    return ValueListenableBuilder<Offset>(
      valueListenable: slide,
      builder: (context, slide, child) {
        final progress = (slide.dx / _voiceSlideDistance).clamp(0.0, 1.0);
        return Align(
          alignment: AlignmentDirectional(1 - 2 * progress, 0),
          child: Opacity(opacity: 1 - progress, child: child),
        );
      },
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.chevron_left_rounded, size: 20, color: color),
          Flexible(
            child: Text(
              context.l10n.voiceRecordSlideToCancel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}

/// Floats above the pressed button and rises with the finger. It offers the
/// lock, and says that letting go cancels once the finger has gone far enough
/// left for that, when sliding up no longer locks.
class _VoiceSlideOutcomeHint extends StatelessWidget {
  final ValueListenable<Offset> slide;

  const _VoiceSlideOutcomeHint({required this.slide});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    const distance = _voiceSlideDistance;

    return ValueListenableBuilder<Offset>(
      valueListenable: slide,
      builder: (context, slide, _) {
        final willCancel = slide.dx >= distance;
        final foreground = willCancel
            ? colorScheme.onErrorContainer
            : colorScheme.onSecondaryContainer;
        return Transform.translate(
          offset: Offset(0, -(slide.dy / distance).clamp(0.0, 1.0) * distance),
          child: Material(
            color: willCancel
                ? colorScheme.errorContainer
                : colorScheme.secondaryContainer,
            elevation: 2,
            borderRadius: BorderRadius.circular(20),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    willCancel
                        ? Icons.delete_outline_rounded
                        : Icons.lock_outline_rounded,
                    size: 18,
                    color: foreground,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    willCancel
                        ? l10n.voiceRecordReleaseToCancel
                        : l10n.voiceRecordSlideUpToLock,
                    style: Theme.of(context).textTheme.labelMedium
                        ?.copyWith(color: foreground),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Records a voice message: a touch records while pressed, sliding away
/// cancels on release and sliding up locks the recording. A mouse click,
/// the keyboard and assistive technology go straight to the locked recording,
/// since they have no press to slide, and work the button like any other.
///
/// A touch follows raw pointer events instead, because in the gesture arena
/// any movement past the tap slop would lose the press. It claims the arena
/// at once, which keeps the button from seeing it as a tap as well.
class _VoiceRecordButton extends StatefulWidget {
  final bool isHolding;
  final ValueNotifier<Offset> slide;
  final Future<void> Function({required bool locked}) onStart;
  final Future<void> Function({bool discard}) onFinish;
  final VoidCallback onLock;

  const _VoiceRecordButton({
    super.key,
    required this.isHolding,
    required this.slide,
    required this.onStart,
    required this.onFinish,
    required this.onLock,
  });

  @override
  State<_VoiceRecordButton> createState() => _VoiceRecordButtonState();
}

class _VoiceRecordButtonState extends State<_VoiceRecordButton> {
  static const _pressedDevices = {
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
    PointerDeviceKind.invertedStylus,
    PointerDeviceKind.unknown,
  };

  final WidgetStatesController _buttonStates = WidgetStatesController();

  /// The touch that holds the recording.
  int? _holdingPointer;
  Offset _holdOrigin = Offset.zero;
  bool _hasLocked = false;

  @override
  void dispose() {
    _buttonStates.dispose();
    super.dispose();
  }

  void _activate() {
    if (widget.isHolding) {
      widget.onLock();
      return;
    }
    _start(locked: true);
  }

  void _start({required bool locked}) {
    unawaited(HapticFeedback.mediumImpact());
    unawaited(widget.onStart(locked: locked));
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_holdingPointer != null || !_pressedDevices.contains(event.kind)) {
      return;
    }
    _holdingPointer = event.pointer;
    _holdOrigin = event.position;
    _hasLocked = false;
    _buttonStates.update(WidgetState.pressed, true);
    _start(locked: false);
  }

  /// How far [position] is from where the press began: toward the start of
  /// the line, which is where the composer has room, and upward.
  Offset _slideTo(Offset position) {
    final moved = position - _holdOrigin;
    final towardStart = Directionality.of(context) == TextDirection.ltr
        ? -moved.dx
        : moved.dx;
    return Offset(math.max(towardStart, 0), math.max(-moved.dy, 0));
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.pointer != _holdingPointer || _hasLocked || !mounted) {
      return;
    }
    final slide = _slideTo(event.position);
    const distance = _voiceSlideDistance;
    if (slide.dy >= distance && slide.dx < distance) {
      _hasLocked = true;
      unawaited(HapticFeedback.mediumImpact());
      widget.onLock();
      return;
    }
    widget.slide.value = slide;
  }

  void _onPointerUp(PointerUpEvent event) {
    if (event.pointer != _holdingPointer) {
      return;
    }
    _endHold();
    if (_hasLocked) {
      return;
    }
    final discard =
        mounted && _slideTo(event.position).dx >= _voiceSlideDistance;
    unawaited(
      discard ? HapticFeedback.selectionClick() : HapticFeedback.lightImpact(),
    );
    unawaited(widget.onFinish(discard: discard));
  }

  /// The system took the press away, for a call for instance. That is no
  /// decision of the user's, so nothing recorded goes away.
  void _onPointerCancel(PointerCancelEvent event) {
    if (event.pointer != _holdingPointer) {
      return;
    }
    _endHold();
    if (!_hasLocked) {
      widget.onLock();
    }
  }

  /// A lock swaps this button for the send button under the finger, so the
  /// press may well end after it is gone.
  void _endHold() {
    _holdingPointer = null;
    if (mounted) {
      _buttonStates.update(WidgetState.pressed, false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final isHolding = widget.isHolding;

    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: Semantics(
        button: true,
        enabled: true,
        focusable: true,
        label: l10n.voiceRecordLabel,
        value: isHolding
            ? l10n.voiceRecordValueRecording
            : l10n.voiceRecordValueNotRecording,
        hint: l10n.voiceRecordHintStart,
        onTap: _activate,
        child: Tooltip(
          message: l10n.voiceRecordTooltipStart,
          // Long-press tooltips would steal the press-and-hold gesture.
          triggerMode: TooltipTriggerMode.manual,
          excludeFromSemantics: true,
          child: Listener(
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: _onPointerUp,
            onPointerCancel: _onPointerCancel,
            child: RawGestureDetector(
              excludeFromSemantics: true,
              gestures: {
                EagerGestureRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                      EagerGestureRecognizer
                    >(
                      () => EagerGestureRecognizer(
                        supportedDevices: _pressedDevices,
                      ),
                      (_) {},
                    ),
              },
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  _VoiceRecordButtonFace(
                    isHolding: isHolding,
                    slide: widget.slide,
                    states: _buttonStates,
                    onPressed: _activate,
                  ),
                  if (isHolding)
                    PositionedDirectional(
                      end: 0,
                      bottom: 56,
                      child: IgnorePointer(
                        child: _VoiceSlideOutcomeHint(slide: widget.slide),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The button itself; it goes along with a slide, which is painted only, as
/// the press is measured from where it began.
class _VoiceRecordButtonFace extends StatelessWidget {
  final bool isHolding;
  final ValueListenable<Offset> slide;
  final WidgetStatesController states;
  final VoidCallback onPressed;

  const _VoiceRecordButtonFace({
    required this.isHolding,
    required this.slide,
    required this.states,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    const distance = _voiceSlideDistance;
    final towardStart = Directionality.of(context) == TextDirection.ltr
        ? -1.0
        : 1.0;

    return ValueListenableBuilder<Offset>(
      valueListenable: slide,
      builder: (context, slide, _) {
        final willCancel = isHolding && slide.dx >= distance;
        return Transform.translate(
          offset: Offset(
            towardStart * math.min(slide.dx, distance),
            -math.min(slide.dy, distance),
          ),
          child: ExcludeSemantics(
            child: IconButton(
              onPressed: onPressed,
              statesController: states,
              icon: Icon(
                willCancel
                    ? Icons.delete_outline_rounded
                    : Icons.mic_none_rounded,
              ),
              style: IconButton.styleFrom(
                backgroundColor: willCancel
                    ? colorScheme.errorContainer
                    : isHolding
                    ? colorScheme.primary
                    : Colors.transparent,
                foregroundColor: willCancel
                    ? colorScheme.onErrorContainer
                    : isHolding
                    ? colorScheme.onPrimary
                    : colorScheme.onSurfaceVariant,
                minimumSize: const Size(40, 40),
              ),
            ),
          ),
        );
      },
    );
  }
}

@visibleForTesting
Widget voiceRecordButtonForTesting({
  required bool isHolding,
  required ValueNotifier<Offset> slide,
  required Future<void> Function({required bool locked}) onStart,
  required Future<void> Function({bool discard}) onFinish,
  required VoidCallback onLock,
}) {
  return _VoiceRecordButton(
    isHolding: isHolding,
    slide: slide,
    onStart: onStart,
    onFinish: onFinish,
    onLock: onLock,
  );
}

class PendingVoiceRecording {
  final String path;
  final String fileName;
  final String mimeType;
  final Duration duration;

  const PendingVoiceRecording({
    required this.path,
    required this.fileName,
    required this.mimeType,
    required this.duration,
  });
}

/// How a running recording is held: [holding] ends with the press that
/// started it, [locked] goes on hands free until the user decides.
enum VoiceRecordingStage { idle, holding, locked }
