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

/// The player for the voice message that plays on outside its chat: the
/// bubble's own player, to pause, resume and seek it, under who sent it and
/// where, which lead back to the message, with its speed and a way to close
/// it. It shows nothing while nothing plays, or while the chat the message
/// plays in is on screen next to it, whose own bubble shows it:
/// [shownRoomId]'s main timeline (null) and threads, as listed in
/// [shownThreadRootEventIds].
///
/// With [inset] it sits in a pane of its own as a rounded card instead of
/// spanning the full width under a header.
class VoicePlaybackBar extends StatelessWidget {
  @visibleForTesting
  static const sliderKey = Key('voicePlaybackBarSlider');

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
                  onSeek: (position) => playback.seek(track.key, position),
                  onClose: playback.stop,
                )
              : const SizedBox(width: double.infinity),
        );
      },
    );
  }
}

class _VoicePlaybackBarContent extends StatelessWidget {
  /// Below this the waveform would get too short to seek in beside the
  /// title, so the title moves above it.
  static const double _singleRowMinWidth = 560;

  final _VoiceTrack track;
  final _AudioPlaybackSnapshot snapshot;
  final bool inset;
  final VoidCallback onTogglePlayback;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onClose;

  const _VoicePlaybackBarContent({
    required this.track,
    required this.snapshot,
    required this.inset,
    required this.onTogglePlayback,
    required this.onSeek,
    required this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final player = _AudioPlayerSurface(
      // A drag must not outlive its track: the next one has another length,
      // and letting go would seek it to a place meant for this one.
      key: ValueKey(track.key),
      sliderKey: VoicePlaybackBar.sliderKey,
      message: track.message,
      isOnPrimary: false,
      isPlaying: snapshot.playing,
      isLoading: snapshot.isLoading,
      hasError: false,
      position: snapshot.position,
      bufferedPosition: snapshot.bufferedPosition,
      duration: snapshot.duration ?? track.message.audio?.duration,
      onTogglePlayback: onTogglePlayback,
      onSeek: onSeek,
      maxWidth: double.infinity,
    );
    final title = _VoicePlaybackTitle(track: track);
    final actions = [
      const _VoicePlaybackSpeedButton(),
      IconButton(
        tooltip: context.l10n.voicePlayerClose,
        icon: const Icon(Icons.close_rounded),
        color: colorScheme.onSurfaceVariant,
        onPressed: onClose,
      ),
    ];

    final bar = Material(
      color: colorScheme.surfaceContainerHigh,
      borderRadius: inset
          ? const BorderRadius.all(Radius.circular(16))
          : BorderRadius.zero,
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth >= _singleRowMinWidth) {
            return Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 4, 8),
              child: Row(
                children: [
                  Expanded(child: player),
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 220),
                    child: title,
                  ),
                  ...actions,
                ],
              ),
            );
          }
          return Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(4, 4, 4, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(child: title),
                    ...actions,
                  ],
                ),
                const SizedBox(height: 2),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: player,
                ),
              ],
            ),
          );
        },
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

/// Who sent the voice message and where; leads back to the message. It is a
/// target of its own, apart from the waveform, so seeking never navigates.
class _VoicePlaybackTitle extends StatelessWidget {
  final _VoiceTrack track;

  const _VoicePlaybackTitle({required this.track});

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
    final senderName = track.message.isMe
        ? l10n.roomTileSenderYou
        : track.message.senderName;
    return Semantics(
      button: true,
      label: l10n.voicePlayerShowMessage,
      child: Tooltip(
        message: l10n.voicePlayerShowMessage,
        excludeFromSemantics: true,
        child: InkWell(
          borderRadius: const BorderRadius.all(Radius.circular(8)),
          onTap: _showMessage,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(8, 4, 4, 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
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
                        track.roomName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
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
