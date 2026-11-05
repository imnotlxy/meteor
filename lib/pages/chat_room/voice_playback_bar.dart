part of 'chat_room_page.dart';

/// Lets voice playback follow [settings]: its speed, playing on to the next
/// unheard voice message, and keeping on once its chat is closed. Pass null
/// to stop following them.
void bindVoicePlaybackSettings(AppSettingsController? settings) {
  _MessageAudioPlaybackController.settings?.removeListener(
    _applyVoicePlaybackSettings,
  );
  _MessageAudioPlaybackController.settings = settings;
  settings?.addListener(_applyVoicePlaybackSettings);
  _applyVoicePlaybackSettings();
}

void _applyVoicePlaybackSettings() =>
    _MessageAudioPlaybackController.instance.applySettings();

/// A thin player for the voice message that plays on outside its chat:
/// pauses or resumes it, changes its speed, closes it, and leads back to the
/// message when tapped. It shows nothing while nothing plays, or while the
/// chat the message plays in is on screen next to it, whose own bubble shows
/// it: [shownRoomId]'s main timeline (null) and threads, as listed in
/// [shownThreadRootEventIds].
///
/// With [inset] it sits in a pane of its own as a rounded card instead of
/// spanning the full width under a header.
class VoicePlaybackBar extends StatelessWidget {
  final String? shownRoomId;
  final Set<String?> shownThreadRootEventIds;
  final bool inset;

  const VoicePlaybackBar({
    this.shownRoomId,
    this.shownThreadRootEventIds = const {null},
    this.inset = false,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final playback = _MessageAudioPlaybackController.instance;
    return ValueListenableBuilder<_AudioPlaybackSnapshot>(
      valueListenable: playback.snapshot,
      builder: (context, snapshot, _) {
        final track = snapshot.track;
        final isShown =
            track != null &&
            snapshot.activeKey == track.key &&
            !snapshot.ended &&
            snapshot.error == null &&
            !(track.roomId == shownRoomId &&
                shownThreadRootEventIds.contains(track.threadRootEventId));
        return AnimatedSize(
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: isShown
              ? _VoicePlaybackBarContent(
                  track: track,
                  snapshot: snapshot,
                  inset: inset,
                  onTogglePlayback: () => unawaited(playback.togglePlayback()),
                  onClose: playback.stop,
                )
              : const SizedBox(width: double.infinity),
        );
      },
    );
  }
}

class _VoicePlaybackBarContent extends StatelessWidget {
  final _VoiceTrack track;
  final _AudioPlaybackSnapshot snapshot;
  final bool inset;
  final VoidCallback onTogglePlayback;
  final VoidCallback onClose;

  const _VoicePlaybackBarContent({
    required this.track,
    required this.snapshot,
    required this.inset,
    required this.onTogglePlayback,
    required this.onClose,
  });

  void _showMessage() {
    MatrixLinkRouter.instance.open(
      MatrixRoomLink(track.roomId, eventId: track.message.eventId),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final duration = snapshot.duration ?? track.message.audioDuration;
    final durationMillis = duration?.inMilliseconds ?? 0;
    final progress = durationMillis <= 0
        ? 0.0
        : (snapshot.position.inMilliseconds / durationMillis).clamp(0.0, 1.0);
    final senderName = track.message.isMe
        ? l10n.roomTileSenderYou
        : track.message.senderName;
    final borderRadius = inset
        ? const BorderRadius.all(Radius.circular(16))
        : BorderRadius.zero;

    final bar = Material(
      color: colorScheme.surfaceContainerHigh,
      borderRadius: borderRadius,
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            label: l10n.voicePlayerShowMessage,
            child: InkWell(
              onTap: _showMessage,
              child: SizedBox(
                height: 54,
                child: Row(
                  children: [
                    const SizedBox(width: 4),
                    _VoicePlaybackToggle(
                      isPlaying: snapshot.playing,
                      isLoading: snapshot.isLoading,
                      onPressed: onTogglePlayback,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            senderName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.titleSmall?.copyWith(
                              color: colorScheme.onSurface,
                            ),
                          ),
                          Text(
                            '${track.roomName} · '
                            '${_formatAudioTime(snapshot.position, duration)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const _VoicePlaybackSpeedButton(),
                    IconButton(
                      tooltip: l10n.voicePlayerClose,
                      icon: const Icon(Icons.close_rounded),
                      color: colorScheme.onSurfaceVariant,
                      onPressed: onClose,
                    ),
                    const SizedBox(width: 4),
                  ],
                ),
              ),
            ),
          ),
          LinearProgressIndicator(
            value: progress,
            minHeight: 2,
            color: colorScheme.primary,
            backgroundColor: Colors.transparent,
          ),
        ],
      ),
    );

    if (!inset) {
      return bar;
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: bar,
    );
  }
}

class _VoicePlaybackToggle extends StatelessWidget {
  final bool isPlaying;
  final bool isLoading;
  final VoidCallback onPressed;

  const _VoicePlaybackToggle({
    required this.isPlaying,
    required this.isLoading,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    if (isLoading) {
      return SizedBox.square(
        dimension: 48,
        child: Padding(
          padding: const EdgeInsets.all(15),
          child: CircularProgressIndicator(
            strokeWidth: 2.4,
            color: colorScheme.primary,
          ),
        ),
      );
    }
    return IconButton(
      tooltip: isPlaying ? l10n.voicePlayerPause : l10n.voicePlayerPlay,
      color: colorScheme.primary,
      icon: Icon(isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
      onPressed: onPressed,
    );
  }
}

/// Steps through the playback speeds; the choice is a setting, so it holds
/// for every voice message until changed again.
class _VoicePlaybackSpeedButton extends StatelessWidget {
  const _VoicePlaybackSpeedButton();

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.maybeOf(context);
    if (settings == null) {
      return const SizedBox.shrink();
    }
    final colorScheme = Theme.of(context).colorScheme;
    final speed = settings.voicePlaybackSpeed;
    final isFaster = speed != VoicePlaybackSpeed.normal;
    return Tooltip(
      message: context.l10n.voicePlayerSpeed,
      child: TextButton(
        style: TextButton.styleFrom(
          minimumSize: const Size(48, 40),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          foregroundColor: isFaster
              ? colorScheme.primary
              : colorScheme.onSurfaceVariant,
          textStyle: Theme.of(context).textTheme.labelLarge,
        ),
        // The new speed applies at once even if saving it fails; the next
        // change of any setting writes it again.
        onPressed: () => settings.setVoicePlaybackSpeed(speed.next).ignore(),
        child: Text(speed.label),
      ),
    );
  }
}
