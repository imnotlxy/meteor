// One device of a call as a tile: its camera, or its person while it sends
// none, with its name and what to know about its media. Each tile follows
// its own device only, so that a speaker change repaints one tile.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart'
    show VideoTrack, VideoViewFit;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/avatar.dart';

import 'call_media_select.dart';
import 'call_stage_model.dart';
import 'call_video_view.dart';

/// The profiles of the call's members, each looked up once.
typedef CallProfileOf = ValueListenable<RoomMemberProfile?> Function(
  String userId,
);

ValueListenable<RoomMemberProfile?> noCallProfile(String userId) =>
    const _NoProfile();

class _NoProfile implements ValueListenable<RoomMemberProfile?> {
  const _NoProfile();

  @override
  RoomMemberProfile? get value => null;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

/// What a tile shows of its device, `==` while the tile would look the
/// same.
@immutable
class CallTileView {
  const CallTileView({
    required this.id,
    this.userId,
    this.video,
    this.hasMedia = true,
    this.muted = false,
    this.speaking = false,
    this.unverified = false,
    this.undecryptable = false,
  });

  final CallTileId id;

  /// The member's user, `null` for this device and for media no member
  /// claims.
  final String? userId;

  /// The camera, or the shared screen of [CallTileId.isScreenShare], while
  /// it sends and, for the screen, decrypts.
  final VideoTrack? video;

  /// Whether the device is on the SFU yet.
  final bool hasMedia;
  final bool muted;
  final bool speaking;
  final bool unverified;
  final bool undecryptable;

  bool get unknown => !id.isSelf && userId == null;

  /// As this, without [video].
  CallTileView get withoutVideo => CallTileView(
    id: id,
    userId: userId,
    hasMedia: hasMedia,
    muted: muted,
    speaking: speaking,
    unverified: unverified,
    undecryptable: undecryptable,
  );
  bool get screenShare => id.isScreenShare;

  @override
  bool operator ==(Object other) =>
      other is CallTileView &&
      other.id == id &&
      other.userId == userId &&
      identical(other.video, video) &&
      other.hasMedia == hasMedia &&
      other.muted == muted &&
      other.speaking == speaking &&
      other.unverified == unverified &&
      other.undecryptable == undecryptable;

  @override
  int get hashCode => Object.hash(
    id,
    userId,
    video,
    hasMedia,
    muted,
    speaking,
    unverified,
    undecryptable,
  );
}

/// The tile [id] of [state], `null` once its device left.
CallTileView? callTileViewOf(CallMediaState state, CallTileId id) {
  if (id.isSelf) {
    final local = state.local;
    return CallTileView(
      id: id,
      video: local.cameraOn ? local.video : null,
      muted: !local.microphoneOn,
    );
  }
  final participant = state.participants.where(id.matches).firstOrNull;
  if (participant == null) return null;
  if (id.isScreenShare) {
    if (!participant.hasScreenShare) return null;
    return CallTileView(
      id: id,
      userId: participant.member?.userId,
      // A screen that does not decrypt shows nothing of it, not even what
      // got through before its key went missing.
      video: participant.undecryptable ? null : participant.screenShare,
      unverified: participant.unverifiedDevice,
      undecryptable: participant.undecryptable,
    );
  }
  final hasMedia = participant.identity != null;
  return CallTileView(
    id: id,
    userId: participant.member?.userId,
    video: participant.hasVideo ? participant.video : null,
    hasMedia: hasMedia,
    muted: hasMedia && !participant.hasAudio,
    speaking: participant.speaking,
    unverified: participant.unverifiedDevice,
    undecryptable: participant.undecryptable,
  );
}

/// A tile that follows its device in [media].
class CallTile extends StatelessWidget {
  const CallTile({
    super.key,
    required this.id,
    required this.media,
    required this.profileOf,
    this.pinned = false,
    this.compact = false,
    this.onTogglePin,
  });

  final CallTileId id;
  final ValueListenable<CallMediaState> media;
  final CallProfileOf profileOf;
  final bool pinned;

  /// Small, as in the strip beside the spotlight or floating over it: the
  /// name gives way to the indicators.
  final bool compact;
  final VoidCallback? onTogglePin;

  @override
  Widget build(BuildContext context) {
    return CallMediaSelect<CallTileView?>(
      key: ValueKey(('call-tile', id)),
      media: media,
      select: (state) => callTileViewOf(state, id),
      builder: (context, view) => view == null
          ? const SizedBox.shrink()
          : _TileProfile(
              view: view,
              profileOf: profileOf,
              pinned: pinned,
              compact: compact,
              onTogglePin: onTogglePin,
            ),
    );
  }
}

/// A tile whose device has left, as it last looked while it fades out, but
/// without its video, which ended with it.
class CallTileLeft extends StatelessWidget {
  const CallTileLeft({super.key, required this.view, required this.profileOf});

  final CallTileView view;
  final CallProfileOf profileOf;

  @override
  Widget build(BuildContext context) => _TileProfile(
    view: view.withoutVideo,
    profileOf: profileOf,
    pinned: false,
    compact: false,
    onTogglePin: null,
  );
}

class _TileProfile extends StatelessWidget {
  const _TileProfile({
    required this.view,
    required this.profileOf,
    required this.pinned,
    required this.compact,
    required this.onTogglePin,
  });

  final CallTileView view;
  final CallProfileOf profileOf;
  final bool pinned;
  final bool compact;
  final VoidCallback? onTogglePin;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final userId = view.userId;
    if (userId == null) {
      final name = view.id.isSelf ? l10n.callSelf : l10n.callUnknownParticipant;
      return CallTileContent(
        view: view,
        name: view.screenShare ? l10n.callScreenShareOf(name) : name,
        pinned: pinned,
        compact: compact,
        onTogglePin: onTogglePin,
      );
    }
    return ValueListenableBuilder(
      valueListenable: profileOf(userId),
      builder: (context, profile, _) => CallTileContent(
        view: view,
        name: view.screenShare
            ? l10n.callScreenShareOf(profile?.displayName ?? userId)
            : profile?.displayName ?? userId,
        avatarUrl: profile?.avatarUrl,
        pinned: pinned,
        compact: compact,
        onTogglePin: onTogglePin,
      ),
    );
  }
}

/// What a tile looks like for [view], apart from where it comes from.
class CallTileContent extends StatelessWidget {
  const CallTileContent({
    super.key,
    required this.view,
    required this.name,
    this.avatarUrl,
    this.pinned = false,
    this.compact = false,
    this.onTogglePin,
  });

  final CallTileView view;
  final String name;
  final String? avatarUrl;
  final bool pinned;
  final bool compact;
  final VoidCallback? onTogglePin;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final video = view.video;
    final onTogglePin = this.onTogglePin;
    final states = [
      if (view.unknown) l10n.callUnknownParticipantDetails,
      if (!view.hasMedia) l10n.callTileNoMedia,
      if (view.muted) l10n.callPeerMuted,
      if (view.speaking) l10n.callTileSpeaking,
      if (view.undecryptable) l10n.callTileUndecryptable,
      if (view.unverified) l10n.callPeerUnverified,
    ];

    final tile = ClipRRect(
      borderRadius: BorderRadius.circular(compact ? 8 : 12),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            color: view.unknown
                ? colorScheme.tertiaryContainer
                : colorScheme.surfaceContainerHighest,
          ),
          if (video != null)
            CallVideoView(
              track: video,
              // A screen is read, so all of it shows, where a face may be
              // cropped to fill the tile.
              fit: view.screenShare ? VideoViewFit.contain : VideoViewFit.cover,
            )
          else if (view.screenShare)
            _ScreenPlaceholder(view: view)
          else
            _TileAvatar(view: view, name: name, avatarUrl: avatarUrl),
          PositionedDirectional(
            start: 6,
            end: 6,
            bottom: 6,
            child: Align(
              alignment: AlignmentDirectional.bottomStart,
              child: _TileLabel(view: view, name: name, compact: compact),
            ),
          ),
          if (pinned)
            PositionedDirectional(
              top: 6,
              end: 6,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainer.withValues(alpha: 0.85),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.push_pin,
                    size: 18,
                    color: colorScheme.primary,
                  ),
                ),
              ),
            ),
          // The ring goes over the video, which would hide a border under it.
          IgnorePointer(
            child: AnimatedContainer(
              duration: Motion.of(context).short3,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(compact ? 8 : 12),
                border: Border.all(
                  width: 3,
                  color: view.speaking
                      ? colorScheme.primary
                      : Colors.transparent,
                ),
              ),
            ),
          ),
        ],
      ),
    );

    return Semantics(
      container: true,
      label: [name, ...states].join(', '),
      button: onTogglePin != null,
      hint: onTogglePin == null
          ? null
          : pinned
          ? l10n.callTileUnpin
          : l10n.callTilePin,
      onTap: onTogglePin,
      excludeSemantics: true,
      child: onTogglePin == null
          ? tile
          : _PinTarget(pinned: pinned, onTogglePin: onTogglePin, child: tile),
    );
  }
}

/// Tapping a tile, or Enter or Space on it, puts it in the spotlight, or back.
class _PinTarget extends StatelessWidget {
  const _PinTarget({
    required this.pinned,
    required this.onTogglePin,
    required this.child,
  });

  final bool pinned;
  final VoidCallback onTogglePin;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: pinned ? l10n.callTileUnpin : l10n.callTilePin,
      waitDuration: const Duration(milliseconds: 600),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          focusColor: colorScheme.primary.withValues(alpha: 0.24),
          onTap: onTogglePin,
          child: child,
        ),
      ),
    );
  }
}

/// A shared screen with nothing to show yet, or that does not decrypt.
class _ScreenPlaceholder extends StatelessWidget {
  const _ScreenPlaceholder({required this.view});

  final CallTileView view;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) => Center(
        child: Icon(
          view.undecryptable ? Icons.lock_outline : Icons.screen_share_outlined,
          size: (constraints.biggest.shortestSide * 0.3).clamp(16.0, 64.0),
          color: view.undecryptable
              ? colorScheme.error
              : colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

class _TileAvatar extends StatelessWidget {
  const _TileAvatar({
    required this.view,
    required this.name,
    required this.avatarUrl,
  });

  final CallTileView view;
  final String name;
  final String? avatarUrl;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final radius = (constraints.biggest.shortestSide * 0.22).clamp(
          12.0,
          56.0,
        );
        if (view.unknown) {
          return Center(
            child: Icon(
              Icons.help_outline,
              size: radius * 1.6,
              color: colorScheme.onTertiaryContainer,
            ),
          );
        }
        return Center(
          child: Opacity(
            opacity: view.hasMedia ? 1 : 0.5,
            child: Avatar(name: name, avatarUrl: avatarUrl, radius: radius),
          ),
        );
      },
    );
  }
}

/// The name, and icons for a muted microphone, media that does not decrypt
/// and a device nobody vouches for.
class _TileLabel extends StatelessWidget {
  const _TileLabel({
    required this.view,
    required this.name,
    required this.compact,
  });

  final CallTileView view;
  final String name;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final foreground = colorScheme.onSurface;
    Widget indicator(IconData icon, String tooltip, Color color) => Padding(
      padding: const EdgeInsetsDirectional.only(end: 4),
      child: Tooltip(
        message: tooltip,
        child: Icon(icon, size: 16, color: color),
      ),
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (view.screenShare)
              indicator(
                Icons.screen_share_outlined,
                l10n.callTileScreenShare,
                foreground,
              ),
            if (view.muted)
              indicator(Icons.mic_off, l10n.callPeerMuted, foreground),
            if (view.undecryptable)
              indicator(
                Icons.lock_outline,
                l10n.callTileUndecryptable,
                colorScheme.error,
              ),
            if (view.unverified)
              indicator(
                Icons.gpp_maybe_outlined,
                l10n.callPeerUnverified,
                colorScheme.tertiary,
              ),
            if (view.unknown)
              indicator(
                Icons.help_outline,
                l10n.callUnknownParticipantDetails,
                colorScheme.tertiary,
              ),
            Flexible(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    (compact
                            ? theme.textTheme.labelSmall
                            : theme.textTheme.labelLarge)
                        ?.copyWith(color: foreground),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The profiles of a call's members, each looked up once while the call
/// screen is up.
class CallProfiles {
  CallProfiles(this._lookUp);

  final Future<RoomMemberProfile?> Function(String userId) _lookUp;
  final _profiles = <String, ValueNotifier<RoomMemberProfile?>>{};
  var _disposed = false;

  ValueListenable<RoomMemberProfile?> of(String userId) {
    final known = _profiles[userId];
    if (known != null) return known;
    final profile = _profiles[userId] = ValueNotifier(null);
    unawaited(_load(userId, profile));
    return profile;
  }

  Future<void> _load(
    String userId,
    ValueNotifier<RoomMemberProfile?> profile,
  ) async {
    try {
      final found = await _lookUp(userId);
      if (!_disposed) profile.value = found;
    } on Exception {
      // The user id stands in for the name.
    }
  }

  void dispose() {
    _disposed = true;
    for (final profile in _profiles.values) {
      profile.dispose();
    }
  }
}
