// The call this device is in while its screen is not up: a small dark bar
// floating at the bottom of the list, or of the page, with who the call is
// with, or the camera of whoever speaks, how long it has gone on, and
// buttons to mute and hang up. Tapping it brings the call screen back.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart'
    show VideoTrack, VideoViewFit;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import 'call_media_select.dart';
import 'call_peer.dart';
import 'call_scope.dart';
import 'call_status.dart';
import 'call_video_view.dart';
import 'call_widgets.dart';

/// Where a page keeps room for the bar, e.g. above its navigation bar. Shows
/// nothing while there is no call to come back to, and opens and closes as
/// the chat page's banners do.
class CallMiniBarSlot extends StatelessWidget {
  const CallMiniBarSlot({
    super.key,
    this.padding = _defaultPadding,
    this.bottomSafeArea = false,
  });

  static const _defaultPadding = EdgeInsets.fromLTRB(12, 0, 12, 8);

  final EdgeInsetsGeometry padding;

  /// Whether the bar keeps clear of the system's bottom insets itself, where
  /// nothing under it does.
  final bool bottomSafeArea;

  @override
  Widget build(BuildContext context) {
    final scope = CallScope.maybeOf(context);
    if (scope == null) return const SizedBox.shrink();
    final center = scope.center;
    return ListenableBuilder(
      listenable: center,
      builder: (context, _) {
        final active = center.active;
        return MotionReveal(
          child: active == null || center.screenShown
              ? null
              : SafeArea(
                  top: false,
                  bottom: bottomSafeArea,
                  child: Padding(
                    padding: padding,
                    child: CallMiniBar(
                      call: active,
                      center: center,
                      onOpen: scope.showCallScreen,
                    ),
                  ),
                ),
        );
      },
    );
  }
}

class CallMiniBar extends StatelessWidget {
  const CallMiniBar({
    super.key,
    required this.call,
    required this.center,
    required this.onOpen,
    this.tooltips = true,
  });

  final ActiveCall call;
  final CallCenter center;
  final VoidCallback onOpen;

  /// Off where no overlay is above the bar to show them in.
  final bool tooltips;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final foreground = colorScheme.onInverseSurface;

    return CallPeerBuilder(
      call: call,
      directory: center.directory,
      builder: (context, peer, media) {
        final status = callStatusOf(
          media: media,
          direction: call.direction,
          joinError: call.joinError,
          end: call.end,
        );
        final ended = status.stage == CallStage.ended;
        final session = media.session;
        final since = session == null ? null : callConnectedSince(session);
        final inCall = status.stage == CallStage.inCall;
        final room = call.room;
        final others = session == null ? 0 : othersIn(session).length;
        // A group call goes by its room, unless it is down to one other.
        final name = room != null && !room.isDirect && others != 1
            ? l10n.callInRoom(room.name)
            : peer.name;
        final microphoneOn =
            media.local.microphoneWanted && !call.microphoneDenied;
        final statusStyle = theme.textTheme.bodySmall?.copyWith(
          color: foreground.withValues(alpha: 0.8),
        );

        return Semantics(
          container: true,
          button: true,
          label: l10n.callWith(name),
          child: Material(
            color: colorScheme.inverseSurface,
            elevation: 3,
            shadowColor: colorScheme.shadow,
            borderRadius: BorderRadius.circular(20),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onOpen,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 8, 8),
                child: Row(
                  children: [
                    ExcludeSemantics(
                      child: _BarPicture(
                        media: call.media.state,
                        inCall: inCall,
                        avatar: (speaking) => CallAvatar(
                          name: peer.name,
                          avatarUrl: peer.avatarUrl,
                          radius: 20,
                          speaking: speaking,
                          speakingColor: colorScheme.inversePrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ExcludeSemantics(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleSmall?.copyWith(
                                color: foreground,
                              ),
                            ),
                            if (status.stage == CallStage.inCall &&
                                since != null)
                              CallDurationText(
                                since: since,
                                style: statusStyle,
                                format: l10n.callMiniInCall,
                              )
                            else
                              Text(
                                callStageText(l10n, status.stage),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: statusStyle,
                              ),
                          ],
                        ),
                      ),
                    ),
                    if (!ended && media.local.screenShareOn)
                      IconButton(
                        key: const ValueKey('call-bar-stop-screen-share'),
                        color: foreground,
                        tooltip: tooltips ? l10n.callStopScreenShare : null,
                        onPressed: () =>
                            unawaited(call.media.setScreenShareEnabled(false)),
                        icon: Icon(
                          Icons.stop_screen_share_outlined,
                          semanticLabel: tooltips
                              ? null
                              : l10n.callStopScreenShare,
                        ),
                      ),
                    if (!ended)
                      IconButton(
                        color: foreground,
                        tooltip: tooltips
                            ? (microphoneOn ? l10n.callMute : l10n.callUnmute)
                            : null,
                        onPressed: () => unawaited(
                          center.setMicrophoneEnabled(!microphoneOn),
                        ),
                        icon: Icon(
                          microphoneOn ? Icons.mic : Icons.mic_off,
                          semanticLabel: tooltips
                              ? null
                              : (microphoneOn
                                    ? l10n.callMute
                                    : l10n.callUnmute),
                        ),
                      ),
                    const SizedBox(width: 4),
                    IconButton.filled(
                      style: IconButton.styleFrom(
                        fixedSize: const Size.square(44),
                        backgroundColor: ended
                            ? colorScheme.onInverseSurface
                            : colorScheme.error,
                        foregroundColor: ended
                            ? colorScheme.inverseSurface
                            : colorScheme.onError,
                      ),
                      tooltip: tooltips
                          ? (ended ? l10n.callClose : l10n.callHangUp)
                          : null,
                      onPressed: () =>
                          unawaited(ended ? center.dismiss() : center.hangUp()),
                      icon: Icon(
                        ended ? Icons.close : Icons.call_end,
                        size: 20,
                        semanticLabel: tooltips
                            ? null
                            : (ended ? l10n.callClose : l10n.callHangUp),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// The camera of whoever speaks, or else of the first who sends video; the
/// avatar, with its ring while someone speaks, as long as nobody does.
class _BarPicture extends StatelessWidget {
  const _BarPicture({
    required this.media,
    required this.inCall,
    required this.avatar,
  });

  final ValueListenable<CallMediaState> media;
  final bool inCall;
  final Widget Function(bool speaking) avatar;

  static (VideoTrack?, bool) _pictureOf(CallMediaState state) {
    final sending = state.participants.where(
      (p) => p.hasVideo && p.video != null,
    );
    final video =
        (sending.where((p) => p.speaking).firstOrNull ?? sending.firstOrNull)
            ?.video;
    final speaking = state.participants.any(
      (p) => p.member != null && p.speaking,
    );
    // The ring only shows without video, so who speaks matters no further.
    return (video, video == null && speaking);
  }

  @override
  Widget build(BuildContext context) {
    return CallMediaSelect<(VideoTrack?, bool)>(
      media: media,
      select: _pictureOf,
      builder: (context, picture) {
        final video = picture.$1;
        if (video == null) return avatar(inCall && picture.$2);
        return ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(
            width: 64,
            height: 44,
            child: CallVideoView(track: video, fit: VideoViewFit.cover),
          ),
        );
      },
    );
  }
}
