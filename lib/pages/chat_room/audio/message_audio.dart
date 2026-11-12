/// Audio and voice messages: their players, the playback that continues
/// through a chat's voice messages, and their transcription.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/pages/chat_room/media/file_download.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/playback_problem.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:meteor/widgets/playback_problem_view.dart';
import 'package:meteor_speech/meteor_speech.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_animated_size.dart';
import 'package:meteor/widgets/motion_reveal.dart';

part 'message_audio_repository.dart';
part 'message_audio_transcription.dart';
part 'voice_playback_bar.dart';

@visibleForTesting
Widget audioMessageContentForTesting({
  required String roomId,
  required ChatMessage message,
}) => AudioMessageContent(
  roomId: roomId,
  message: message,
  audio: message.audio!,
  bodyStyle: const TextStyle(),
);

/// An open chat page's part in voice playback, as far as tests need it.
@visibleForTesting
class VoiceQueueOfferForTesting {
  final MessageAudioPlaybackController _playback;
  final VoiceQueueSource _source;
  final ChatTimelineSource _timeline;

  VoiceQueueOfferForTesting._(this._playback, this._source, this._timeline);

  /// Tells playback the page's messages changed, as a loaded snapshot does.
  void messagesChanged() => _playback.handleQueueChanged(_source);

  /// Closes the page, which disposes its timeline unless playback took it.
  void close() {
    if (!_playback.detachQueue(_source)) {
      _timeline.dispose();
    }
  }
}

/// Offers what [timeline] holds to play on from, as an open chat page of
/// [roomId] does; [messages] tells what the page has loaded so far, which
/// defaults to what [timeline] holds.
@visibleForTesting
VoiceQueueOfferForTesting offerVoiceQueueForTesting({
  required String roomId,
  required String roomName,
  required ChatTimelineSource timeline,
  String? threadRootEventId,
  List<ChatMessage> Function()? messages,
}) {
  final source = VoiceQueueSource(
    roomId: roomId,
    threadRootEventId: threadRootEventId,
    readRoomName: () => roomName,
    readMessages: messages ?? () => timeline.readMessages() ?? const [],
    readTimeline: () => timeline,
  );
  final playback = MessageAudioPlaybackController.instance..attachQueue(source);
  return VoiceQueueOfferForTesting._(playback, source, timeline);
}

/// Forgets every voice message's file and starts over with a new player, so
/// each test starts from nothing; [resolveProblem] stands in for asking
/// GStreamer. Call it outside a test's fake clock, e.g. in `setUp`.
@visibleForTesting
Future<void> resetVoicePlaybackForTesting({
  PlaybackProblemResolver resolveProblem = PlaybackProblem.forFile,
}) async {
  MessageAudioRepository.instance.clear();
  final previous = MessageAudioPlaybackController.instance;
  previous.stop();
  MessageAudioPlaybackController.instance = MessageAudioPlaybackController._()
    ..resolveProblem = resolveProblem;
  // The old player may be waiting on a test clock that no longer runs, so
  // its disposal is not awaited.
  unawaited(previous._player.dispose());
}

class AudioMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final ChatAudio audio;
  final TextStyle bodyStyle;
  final ValueChanged<String>? onMentionTap;
  final MentionColors? mentionColors;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const AudioMessageContent({
    super.key,
    required this.roomId,
    required this.message,
    required this.audio,
    required this.bodyStyle,
    this.onMentionTap,
    this.mentionColors,
    this.linkColor,
    this.bodyTrailingInset,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _MessageAudioPlayer(
          roomId: roomId,
          message: message,
          trailing: MediaDownloadButton(
            roomId: roomId,
            source: audio.source,
            fileName: audio.fileName,
            mimeType: audio.mimeType,
            size: audio.size,
            color: message.isMe
                ? Theme.of(context).colorScheme.onPrimary
                : Theme.of(context).colorScheme.primary,
          ),
        ),
        _AudioTranscriptionContent(roomId: roomId, message: message),
        if (message.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          MessageText(
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
            onMentionTap: onMentionTap,
            mentionColors: mentionColors,
            linkColor: linkColor,
            selectable: true,
            trailingInset: bodyTrailingInset,
            spoilerScope: textSpoilerScope(message),
            detailsScope: MessageDetailsScope.of(roomId, message),
            quotableMessageId: message.id,
          ),
        ],
      ],
    );
  }
}

class _AudioTranscriptionContent extends StatefulWidget {
  final String roomId;
  final ChatMessage message;

  const _AudioTranscriptionContent({
    required this.roomId,
    required this.message,
  });

  @override
  State<_AudioTranscriptionContent> createState() =>
      _AudioTranscriptionContentState();
}

class _AudioTranscriptionContentState
    extends State<_AudioTranscriptionContent> {
  static final MessageAudioTranscriptionRepository _repository =
      MessageAudioTranscriptionRepository.instance;

  KeyedSubscription? _subscription;
  String? _activeKey;
  AudioTranscriptionSnapshot _snapshot = AudioTranscriptionSnapshot.idle;

  @override
  void initState() {
    super.initState();
    _syncSubscription();
  }

  @override
  void didUpdateWidget(covariant _AudioTranscriptionContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.message.audio?.source != widget.message.audio?.source) {
      _syncSubscription();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  void _syncSubscription() {
    final audioSource = widget.message.audio?.source;
    if (audioSource == null) {
      return;
    }

    final key = MessageAudioRepository.instance.buildKey(
      widget.roomId,
      audioSource,
    );
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleTranscriptionChanged);
    }
    _snapshot = _repository.snapshotFor(key);
  }

  void _handleTranscriptionChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncSubscription);
  }

  @override
  Widget build(BuildContext context) {
    if (_snapshot.status == AudioTranscriptionStatus.idle) {
      return const SizedBox.shrink();
    }

    final colorScheme = Theme.of(context).colorScheme;
    final isMe = widget.message.isMe;
    final foreground = isMe ? colorScheme.onPrimary : colorScheme.onSurface;
    final subtleForeground = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.76)
        : colorScheme.onSurfaceVariant;
    final dividerColor = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.18)
        : colorScheme.outlineVariant.withValues(alpha: 0.72);
    final isLoading = _snapshot.status == AudioTranscriptionStatus.loading;
    final isError = _snapshot.status == AudioTranscriptionStatus.error;
    final body = _snapshot.text ?? _snapshot.message(context.l10n) ?? '';

    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: MotionAnimatedSize(
        duration: Motion.of(context).short4,
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 224, maxWidth: 320),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Divider(height: 1, thickness: 1, color: dividerColor),
              const SizedBox(height: 9),
              Row(
                children: [
                  if (isLoading)
                    SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: subtleForeground,
                      ),
                    )
                  else
                    Icon(
                      isError
                          ? Icons.info_outline_rounded
                          : Icons.auto_awesome_rounded,
                      size: 16,
                      color: subtleForeground,
                    ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      isError
                          ? context.l10n.transcriptionUnavailable
                          : context.l10n.transcriptionTitle,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: subtleForeground,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SelectableText(
                body,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: foreground, height: 1.35),
              ),
              if (_snapshot.mayBeIncomplete) ...[
                const SizedBox(height: 4),
                Text(
                  context.l10n.transcriptionMayBeIncomplete,
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: subtleForeground, height: 1.35),
                ),
              ],
              if (_snapshot.offersSettings)
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: foreground,
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const SpeechRecognitionSettingsPage(),
                    ),
                  ),
                  child: Text(context.l10n.transcriptionOpenSettings),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageAudioPlayer extends StatefulWidget {
  final String roomId;
  final ChatMessage message;

  /// Shown beside the player, above any explanation of why it cannot play.
  final Widget? trailing;

  const _MessageAudioPlayer({
    required this.roomId,
    required this.message,
    this.trailing,
  });

  @override
  State<_MessageAudioPlayer> createState() => _MessageAudioPlayerState();
}

class _MessageAudioPlayerState extends State<_MessageAudioPlayer> {
  static final MessageAudioRepository _repository =
      MessageAudioRepository.instance;
  static MessageAudioPlaybackController get _playback =>
      MessageAudioPlaybackController.instance;

  KeyedSubscription? _subscription;
  late final MessageAudioPlaybackController _listenedPlayback;
  late AudioPlaybackSnapshot _playbackSnapshot;
  String? _activeKey;
  String? _path;
  bool _isPending = false;
  bool _isUnavailable = false;

  @override
  void initState() {
    super.initState();
    _listenedPlayback = _playback;
    _playbackSnapshot = _listenedPlayback.snapshot.value;
    _listenedPlayback.snapshot.addListener(_handlePlaybackChanged);
    _syncAudioRequest();
  }

  @override
  void didUpdateWidget(covariant _MessageAudioPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.message.audio?.source != widget.message.audio?.source) {
      _syncAudioRequest();
    }
  }

  @override
  void dispose() {
    _listenedPlayback.snapshot.removeListener(_handlePlaybackChanged);
    _subscription?.cancel();
    super.dispose();
  }

  /// The player's state only shows in the bubble it plays: the others
  /// rebuild when it starts or stops playing them, not on every position.
  void _handlePlaybackChanged() {
    final previous = _playbackSnapshot;
    _playbackSnapshot = _listenedPlayback.snapshot.value;
    final key = _activeKey;
    if (key != null &&
        (previous.activeKey == key || _playbackSnapshot.activeKey == key)) {
      setState(() {});
    }
  }

  void _syncAudioRequest() {
    final audioSource = widget.message.audio?.source;
    if (audioSource == null) {
      return;
    }

    final key = _repository.buildKey(widget.roomId, audioSource);
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleAudioChanged);
    }

    _path = _repository.cachedPathFor(key);
    _isPending = _repository.isPending(key);
    _isUnavailable = _repository.isUnavailable(key);
    if (_isUnavailable) {
      _playback.markLoadFailed(key);
    }
  }

  void _handleAudioChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncAudioRequest);
  }

  Future<void> _togglePlayback() async {
    final audioSource = widget.message.audio?.source;
    if (audioSource == null) {
      return;
    }

    final key = _repository.buildKey(widget.roomId, audioSource);
    if (_repository.cachedPathFor(key) != null) {
      // Asks for the copy again even right after it was fetched, as only
      // that leases it to the player.
      await _playback.playMessage(
        roomId: widget.roomId,
        message: widget.message,
      );
      return;
    }

    _playback.requestPlaybackWhenReady(
      key,
      roomId: widget.roomId,
      message: widget.message,
    );
    _repository.request(roomId: widget.roomId, message: widget.message);
    setState(_syncAudioRequest);
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _playbackSnapshot;
    final key = _activeKey;
    final isActive = key != null && snapshot.activeKey == key;
    final position = isActive ? snapshot.position : Duration.zero;
    final duration = isActive
        ? snapshot.duration ?? widget.message.audio?.duration
        : widget.message.audio?.duration;
    final bufferedPosition = isActive
        ? snapshot.bufferedPosition
        : (_path == null ? Duration.zero : duration ?? Duration.zero);
    final isLoading =
        (isActive && snapshot.isLoading) || (_path == null && _isPending);
    final hasError = _isUnavailable || (isActive && snapshot.error != null);

    final problem = isActive ? snapshot.problem : null;
    final surface = _AudioPlayerSurface(
      message: widget.message,
      isOnPrimary: widget.message.isMe,
      isPlaying: isActive && snapshot.playing,
      isLoading: isLoading,
      hasError: hasError,
      position: position,
      bufferedPosition: bufferedPosition,
      duration: duration,
      onTogglePlayback: _togglePlayback,
      onSeek: key == null ? null : (position) => _playback.seek(key, position),
    );
    final trailing = widget.trailing;
    final player = trailing == null
        ? surface
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: surface),
              trailing,
            ],
          );
    if (problem == null || problem is MediaNotPlayable) {
      return player;
    }
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        player,
        const SizedBox(height: 6),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: PlaybackProblemView(
            problem: problem,
            compact: true,
            color: widget.message.isMe
                ? colorScheme.onPrimary
                : colorScheme.onSurface,
          ),
        ),
      ],
    );
  }
}

/// The player of an audio message: its play button, its seekable waveform and
/// its time. A message's bubble and the [VoicePlaybackBar] both show it.
class _AudioPlayerSurface extends StatelessWidget {
  final ChatMessage message;

  /// Whether it sits on `colorScheme.primary`, as in the sender's own bubble.
  final bool isOnPrimary;
  final bool isPlaying;
  final bool isLoading;
  final bool hasError;
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;
  final VoidCallback onTogglePlayback;
  final ValueChanged<Duration>? onSeek;
  final double maxWidth;
  final Key? sliderKey;

  const _AudioPlayerSurface({
    required this.message,
    required this.isOnPrimary,
    required this.isPlaying,
    required this.isLoading,
    required this.hasError,
    required this.position,
    required this.bufferedPosition,
    required this.duration,
    required this.onTogglePlayback,
    required this.onSeek,
    this.maxWidth = 320,
    this.sliderKey,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final foreground = isOnPrimary
        ? colorScheme.onPrimary
        : colorScheme.primary;
    final subtleForeground = isOnPrimary
        ? colorScheme.onPrimary.withValues(alpha: 0.76)
        : colorScheme.onSurfaceVariant;
    final trackColor = isOnPrimary
        ? colorScheme.onPrimary.withValues(alpha: 0.22)
        : colorScheme.primary.withValues(alpha: 0.18);
    final bufferedColor = isOnPrimary
        ? colorScheme.onPrimary.withValues(alpha: 0.36)
        : colorScheme.primary.withValues(alpha: 0.32);
    final buttonColor = isOnPrimary
        ? colorScheme.onPrimary.withValues(alpha: 0.16)
        : colorScheme.primaryContainer;

    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: 224, maxWidth: maxWidth),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AudioPlayButton(
            size: 42,
            background: buttonColor,
            foreground: foreground,
            isPlaying: isPlaying,
            isLoading: isLoading,
            errorMessage: hasError ? l10n.audioUnableToLoad : null,
            onToggle: onTogglePlayback,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AudioProgressSlider(
                  key: sliderKey,
                  position: position,
                  bufferedPosition: bufferedPosition,
                  duration: duration,
                  waveformSamples: message.audio?.waveform ?? const [],
                  activeColor: foreground,
                  bufferedColor: bufferedColor,
                  inactiveColor: trackColor,
                  onSeek: hasError ? null : onSeek,
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Icon(
                      message.isVoiceMessage
                          ? Icons.mic_none_rounded
                          : Icons.graphic_eq_rounded,
                      size: 14,
                      color: subtleForeground,
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        hasError
                            ? l10n.audioUnableToLoad
                            : isLoading
                            ? l10n.audioLoading
                            : formatAudioTime(position, duration),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: subtleForeground,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Round play and pause button of an audio player, in a message or in the
/// composer. It turns into an error mark while the audio cannot be played.
class AudioPlayButton extends StatelessWidget {
  final double size;
  final Color background;
  final Color foreground;
  final bool isPlaying;
  final bool isLoading;
  final String? errorMessage;
  final VoidCallback onToggle;

  const AudioPlayButton({
    super.key,
    required this.size,
    required this.background,
    required this.foreground,
    required this.isPlaying,
    required this.isLoading,
    required this.errorMessage,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final errorMessage = this.errorMessage;
    final hasError = errorMessage != null;

    return Tooltip(
      message:
          errorMessage ??
          (isPlaying ? l10n.voicePlayerPause : l10n.voicePlayerPlay),
      child: Semantics(
        button: true,
        enabled: !hasError,
        child: Material(
          color: background,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: hasError ? null : onToggle,
            child: SizedBox.square(
              dimension: size,
              child: AnimatedSwitcher(
                duration: Motion.of(context).short3,
                // Loading can flip back to an icon that has not faded out yet;
                // two children with one key would break the stack, so only the
                // newest of each is kept.
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.center,
                  children: {
                    for (final child in [...previous, ?current])
                      child.key: child,
                  }.values.toList(),
                ),
                child: isLoading
                    ? Padding(
                        key: const ValueKey('loading'),
                        padding: const EdgeInsets.all(11),
                        child: CircularProgressIndicator(
                          strokeWidth: 2.4,
                          color: foreground,
                        ),
                      )
                    : Icon(
                        key: ValueKey(hasError ? 'error' : isPlaying),
                        hasError
                            ? Icons.error_outline_rounded
                            : isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: foreground,
                        size: 26,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class AudioProgressSlider extends StatefulWidget {
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;
  final List<int> waveformSamples;
  final Color activeColor;
  final Color bufferedColor;
  final Color inactiveColor;
  final ValueChanged<Duration>? onSeek;
  final double height;

  const AudioProgressSlider({
    required this.position,
    required this.bufferedPosition,
    required this.duration,
    required this.waveformSamples,
    required this.activeColor,
    required this.bufferedColor,
    required this.inactiveColor,
    required this.onSeek,
    this.height = 28,
    super.key,
  });

  @override
  State<AudioProgressSlider> createState() => _AudioProgressSliderState();
}

class _AudioProgressSliderState extends State<AudioProgressSlider> {
  double? _dragValue;

  void _updateDragValue(Offset localPosition, double width) {
    if (widget.onSeek == null || width <= 0) {
      return;
    }

    final duration = widget.duration;
    final maxMillis = duration?.inMilliseconds ?? 1;
    final safeMaxMillis = maxMillis <= 0 ? 1.0 : maxMillis.toDouble();
    final fraction = (localPosition.dx / width).clamp(0.0, 1.0).toDouble();
    setState(() => _dragValue = fraction * safeMaxMillis);
  }

  void _commitDragValue() {
    final value = _dragValue;
    if (widget.onSeek == null || value == null) {
      return;
    }

    setState(() => _dragValue = null);
    widget.onSeek!(Duration(milliseconds: value.round()));
  }

  @override
  Widget build(BuildContext context) {
    final duration = widget.duration;
    final maxMillis = duration?.inMilliseconds ?? 1;
    final safeMaxMillis = maxMillis <= 0 ? 1.0 : maxMillis.toDouble();
    final positionMillis =
        (_dragValue ?? widget.position.inMilliseconds.toDouble())
            .clamp(0.0, safeMaxMillis)
            .toDouble();
    final progressFraction = positionMillis / safeMaxMillis;
    final bufferedFraction =
        widget.bufferedPosition.inMilliseconds.clamp(0, safeMaxMillis.toInt()) /
        safeMaxMillis;
    final canSeek = widget.onSeek != null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 0.0;

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: canSeek
              ? (details) {
                  _updateDragValue(details.localPosition, width);
                  _commitDragValue();
                }
              : null,
          onHorizontalDragStart: canSeek
              ? (details) => _updateDragValue(details.localPosition, width)
              : null,
          onHorizontalDragUpdate: canSeek
              ? (details) => _updateDragValue(details.localPosition, width)
              : null,
          onHorizontalDragEnd: canSeek ? (_) => _commitDragValue() : null,
          onHorizontalDragCancel: canSeek
              ? () => setState(() => _dragValue = null)
              : null,
          child: SizedBox(
            height: widget.height,
            child: CustomPaint(
              painter: _AudioWaveProgressPainter(
                progressFraction: progressFraction,
                bufferedFraction: bufferedFraction,
                waveformSamples: widget.waveformSamples,
                activeColor: widget.activeColor,
                bufferedColor: widget.bufferedColor,
                inactiveColor: widget.inactiveColor,
                enabled: canSeek,
              ),
              size: Size.infinite,
            ),
          ),
        );
      },
    );
  }
}

class _AudioWaveProgressPainter extends CustomPainter {
  final double progressFraction;
  final double bufferedFraction;
  final List<int> waveformSamples;
  final Color activeColor;
  final Color bufferedColor;
  final Color inactiveColor;
  final bool enabled;

  const _AudioWaveProgressPainter({
    required this.progressFraction,
    required this.bufferedFraction,
    required this.waveformSamples,
    required this.activeColor,
    required this.bufferedColor,
    required this.inactiveColor,
    required this.enabled,
  });

  static const double _minPillarHeight = 5;
  static const double _maxPillarHeight = 17;
  static const double _pillarWidth = 3.2;
  static const double _pillarGap = 3.6;
  static const double _thumbRadius = 5;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) {
      return;
    }

    final progress = progressFraction.clamp(0.0, 1.0).toDouble();
    final buffered = bufferedFraction.clamp(0.0, 1.0).toDouble();
    final progressX = size.width * progress;
    final bufferedX = size.width * buffered;
    final centerY = size.height / 2;
    final inactivePaint = Paint()..color = inactiveColor;
    final bufferedPaint = Paint()..color = bufferedColor;
    final activePaint = Paint()..color = activeColor;

    _drawWavePillars(canvas, size, inactivePaint, 0, size.width);
    if (bufferedX > 0) {
      _drawWavePillars(canvas, size, bufferedPaint, 0, bufferedX);
    }
    if (progressX > 0) {
      _drawWavePillars(canvas, size, activePaint, 0, progressX);
    }

    final thumbPaint = Paint()
      ..color = enabled ? activeColor : activeColor.withValues(alpha: 0.72)
      ..style = PaintingStyle.fill;
    final thumbStrokePaint = Paint()
      ..color = activeColor.withValues(alpha: 0.22)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;

    canvas.drawCircle(
      Offset(progressX, centerY),
      _thumbRadius + 2,
      thumbStrokePaint,
    );
    canvas.drawCircle(Offset(progressX, centerY), _thumbRadius, thumbPaint);
  }

  void _drawWavePillars(
    Canvas canvas,
    Size size,
    Paint paint,
    double startX,
    double endX,
  ) {
    final clippedEndX = endX.clamp(0.0, size.width).toDouble();
    if (clippedEndX <= startX) {
      return;
    }

    canvas.save();
    canvas.clipRect(Rect.fromLTRB(startX, 0, clippedEndX, size.height));

    final centerY = size.height / 2;
    final step = _pillarWidth + _pillarGap;
    final count = math.max(1, (size.width / step).ceil());
    for (var index = 0; index <= count; index++) {
      final x = count == 0 ? 0.0 : size.width * index / count;
      final normalized = size.width <= 0 ? 0.0 : x / size.width;
      final heightFactor = _heightFactorFor(normalized);
      final pillarHeight =
          _minPillarHeight +
          (_maxPillarHeight - _minPillarHeight) * heightFactor;
      final rect = Rect.fromCenter(
        center: Offset(x, centerY),
        width: _pillarWidth,
        height: pillarHeight,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(999)),
        paint,
      );
    }

    canvas.restore();
  }

  double _heightFactorFor(double normalized) {
    if (waveformSamples.isEmpty) {
      final wave = math.sin(normalized * math.pi * 5.2);
      final overtone = math.sin(normalized * math.pi * 13.0 + 0.8);
      final forwardLift = 0.16 + normalized * 0.2;
      return (0.58 + wave * 0.22 + overtone * 0.13 + forwardLift)
          .clamp(0.0, 1.0)
          .toDouble();
    }

    if (waveformSamples.length == 1) {
      return _normalizeAmplitude(waveformSamples.first);
    }

    final samplePosition = normalized * (waveformSamples.length - 1);
    final lowerIndex = samplePosition.floor();
    final upperIndex = math.min(lowerIndex + 1, waveformSamples.length - 1);
    final mix = samplePosition - lowerIndex;
    final lower = _normalizeAmplitude(waveformSamples[lowerIndex]);
    final upper = _normalizeAmplitude(waveformSamples[upperIndex]);
    return lower + (upper - lower) * mix;
  }

  double _normalizeAmplitude(int amplitude) {
    final normalized = (amplitude.clamp(0, 1024) / 1024).toDouble();
    return math.max(0.08, math.pow(normalized, 0.72).toDouble());
  }

  @override
  bool shouldRepaint(covariant _AudioWaveProgressPainter oldDelegate) {
    return oldDelegate.progressFraction != progressFraction ||
        oldDelegate.bufferedFraction != bufferedFraction ||
        oldDelegate.waveformSamples != waveformSamples ||
        oldDelegate.activeColor != activeColor ||
        oldDelegate.bufferedColor != bufferedColor ||
        oldDelegate.inactiveColor != inactiveColor ||
        oldDelegate.enabled != enabled;
  }
}

String formatAudioTime(Duration position, Duration? duration) {
  final total = duration;
  if (total == null || total == Duration.zero) {
    return formatMediaDuration(position);
  }
  return '${formatMediaDuration(position)} / ${formatMediaDuration(total)}';
}
