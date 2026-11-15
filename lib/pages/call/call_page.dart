// The screen of the call this device is in: an app bar to minimize it or go
// to the room's chat, banners for what to watch out for, and the controls in
// a console at the bottom. Between them, a call with one other device and no
// video shows the person on one axis with where the call is at; one with
// video or more people shows tiles. It closes itself once the call is gone,
// and the minimized call bar brings it back while it is not up.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart' show MediaDevice;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/call_media_devices.dart';
import 'package:meteor/services/call/call_system.dart';
import 'package:meteor/services/call/screen_share_platform.dart';
import 'package:meteor/services/call/system_screen_picker.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/close_menu_on_back.dart';

import 'call_media_select.dart';
import 'call_peer.dart';
import 'call_scope.dart';
import 'call_stage_model.dart';
import 'call_status.dart';
import 'call_tile.dart';
import 'call_video_stage.dart';
import 'call_widgets.dart';
import 'screen_share_picker.dart';

class CallPage extends StatefulWidget {
  const CallPage({super.key});

  static Route<void> route() => MaterialPageRoute(
    settings: const RouteSettings(name: 'call'),
    builder: (_) => const CallPage(),
  );

  @override
  State<CallPage> createState() => _CallPageState();
}

class _CallPageState extends State<CallPage> {
  CallCenter? _center;
  ActiveCall? _call;
  CallProfiles? _profiles;
  var _closing = false;

  /// The source picker open for [_call], which goes when the call does.
  Route<String>? _picker;

  CallProfiles _profilesOf(ActiveCall call) => _profiles ??= CallProfiles(
    (userId) async => _center?.directory.member(call.roomId, userId),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final center = CallScope.maybeOf(context)?.center;
    if (center == _center) return;
    _center?.removeListener(_onCenterChanged);
    _center = center;
    _call = center?.active;
    center?.addListener(_onCenterChanged);
  }

  @override
  void dispose() {
    final center = _center;
    final call = _call;
    center?.removeListener(_onCenterChanged);
    _profiles?.dispose();
    final picker = _picker;
    _picker = null;
    // The tree is locked now, and the call layer listens to the center.
    if (picker != null) scheduleMicrotask(() => _remove(picker));
    if (center != null) {
      scheduleMicrotask(() {
        center.screenShown = false;
        // A call that is over has nothing left to come back to.
        if (call != null && call.end != null && center.active == call) {
          unawaited(center.dismiss());
        }
      });
    }
    super.dispose();
  }

  void _onCenterChanged() {
    final active = _center?.active;
    if (active == _call || _closing) return;
    _closePicker();
    if (active != null) {
      // Answering another call hangs this one up and goes on with that.
      _profiles?.dispose();
      setState(() {
        _call = active;
        _profiles = null;
      });
      return;
    }
    _closing = true;
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  void _closePicker() {
    final picker = _picker;
    _picker = null;
    if (picker != null) _remove(picker);
  }

  static void _remove(Route<String> route) {
    if (route.isActive) route.navigator?.removeRoute(route);
  }

  /// Asks what to share only where the system would not.
  Future<void> _setScreenShare(ActiveCall call, bool enabled) async {
    final media = call.media;
    if (!enabled) return media.setScreenShareEnabled(false);
    String? source;
    if (media.screenSharing.picker == ScreenSharePicker.app) {
      _closePicker();
      final picker = _picker = screenSharePickerRoute(
        context,
        sources: media.screenShareSources,
      );
      source = await Navigator.of(context).push(picker);
      if (identical(_picker, picker)) _picker = null;
      if (source == null || !mounted || _call != call) return;
    }
    await media.setScreenShareEnabled(true, source: source);
  }

  @override
  Widget build(BuildContext context) {
    final center = _center;
    final call = _call;
    if (center == null || call == null) return const SizedBox.shrink();
    final profiles = _profilesOf(call);
    final room = call.room;
    return CallPeerBuilder(
      call: call,
      directory: center.directory,
      builder: (context, peer, media) => CallView(
        status: callStatusOf(
          media: media,
          direction: call.direction,
          joinError: call.joinError,
          end: call.end,
        ),
        media: media,
        live: call.media.state,
        profileOf: profiles.of,
        roomName: room?.name ?? peer.name,
        isGroup: room != null && !room.isDirect,
        peerName: peer.name,
        peerAvatarUrl: peer.avatarUrl,
        microphoneDenied: call.microphoneDenied,
        onMinimize: () => Navigator.of(context).maybePop(),
        // The room list closes this page on its way to the room.
        onOpenChat: () =>
            MatrixLinkRouter.instance.open(MatrixRoomLink(call.roomId)),
        onHangUp: () => unawaited(center.hangUp()),
        onClose: () => unawaited(center.dismiss()),
        onRetry: () => unawaited(center.retry()),
        onAllowMicrophone: () => unawaited(center.allowMicrophone()),
        onSetMicrophone: (enabled) =>
            unawaited(center.setMicrophoneEnabled(enabled)),
        onSetCamera: (enabled) => unawaited(center.setCameraEnabled(enabled)),
        canShareScreen: call.media.screenSharing.supported,
        onSetScreenShare: (enabled) =>
            unawaited(_setScreenShare(call, enabled)),
        onOpenScreenShareSettings: () =>
            unawaited(SystemScreenPicker.openSettings()),
        onUseDevice: (device) => unawaited(call.media.useDevice(device)),
        systemAudio: call.systemAudio,
        routes: call.routes,
        currentRoute: call.currentRoute,
        routeRefused: call.routeRefused,
        onRoute: (route) => unawaited(center.setRoute(route)),
      ),
    );
  }
}

/// The call screen's content, for whatever state the call is in.
class CallView extends StatefulWidget {
  const CallView({
    super.key,
    required this.status,
    required this.media,
    this.live,
    this.profileOf = noCallProfile,
    required this.roomName,
    required this.peerName,
    this.peerAvatarUrl,
    this.isGroup = false,
    this.microphoneDenied = false,
    required this.onMinimize,
    required this.onOpenChat,
    required this.onHangUp,
    required this.onClose,
    required this.onRetry,
    required this.onAllowMicrophone,
    required this.onSetMicrophone,
    required this.onSetCamera,
    this.canShareScreen = false,
    this.onSetScreenShare,
    this.onOpenScreenShareSettings,
    required this.onUseDevice,
    this.systemAudio = false,
    this.routes = const [],
    this.currentRoute,
    this.routeRefused = false,
    this.onRoute,
  });

  final CallStatus status;

  /// The media as the screen shows it; [live] for what tiles and the
  /// speaking ring follow by themselves, [media] by default.
  final CallMediaState media;
  final ValueListenable<CallMediaState>? live;
  final CallProfileOf profileOf;
  final String roomName;
  final String peerName;
  final String? peerAvatarUrl;

  /// The room is not a direct chat.
  final bool isGroup;
  final bool microphoneDenied;
  final VoidCallback onMinimize;
  final VoidCallback onOpenChat;
  final VoidCallback onHangUp;
  final VoidCallback onClose;
  final VoidCallback onRetry;
  final VoidCallback onAllowMicrophone;
  final ValueChanged<bool> onSetMicrophone;

  /// Only ever called for the user turning the camera on or off.
  final ValueChanged<bool> onSetCamera;

  /// Whether screens can be shared here at all.
  final bool canShareScreen;

  /// Only ever called for the user starting or stopping a share.
  final ValueChanged<bool>? onSetScreenShare;

  /// Opens the system's settings where the user lets the app record the
  /// screen.
  final VoidCallback? onOpenScreenShareSettings;
  final ValueChanged<MediaDevice> onUseDevice;

  /// The system plays the call's audio at one of [routes], which the user
  /// picks instead of WebRTC's outputs.
  final bool systemAudio;
  final List<TelecomRoute> routes;
  final String? currentRoute;

  /// The system did not play the call where the user last chose.
  final bool routeRefused;
  final ValueChanged<TelecomRoute>? onRoute;

  @override
  State<CallView> createState() => _CallViewState();
}

/// Below this height, as on a phone turned sideways, the console goes to the
/// side to leave the height to the tiles.
const _sideConsoleHeight = 500.0;

class _CallViewState extends State<CallView> {
  CallTileId? _pinned;

  /// The other device, if it has a membership.
  CallMediaParticipant? get _peer =>
      widget.media.participants.where((p) => p.member != null).firstOrNull;

  bool get _microphoneOn =>
      widget.media.local.microphoneWanted && !widget.microphoneDenied;

  bool get _cameraOn => widget.media.local.cameraWanted;

  bool get _screenShareOn => widget.media.local.screenShareOn;

  /// Shared screens the user took out of the spotlight; one shared anew
  /// comes back in.
  final _dismissed = <CallTileId>{};
  CallStageModel? _model;

  @override
  void didUpdateWidget(covariant CallView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _dismissed.retainAll(_sharedScreens());
  }

  Set<CallTileId> _sharedScreens() => {
    for (final p in widget.media.participants)
      if (p.hasScreenShare) CallTileId.screenOf(p),
  };

  void _togglePin(CallTileId id) => setState(() {
    final model = _model;
    if (model != null && model.spotlight == id && model.pinned) {
      if (id.isScreenShare) _dismissed.add(id);
      if (_pinned == id) _pinned = null;
      return;
    }
    _pinned = id;
  });

  /// Every shared screen out of the spotlight, or the first back in.
  void _showScreens(bool show) => setState(() {
    _pinned = null;
    if (show) {
      _dismissed.clear();
    } else {
      _dismissed.addAll(_sharedScreens());
    }
  });

  @override
  Widget build(BuildContext context) {
    final widget = this.widget;
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final media = widget.media;
    final live = widget.live ?? FixedCallMedia(media);
    final status = widget.status;
    final ended = status.stage == CallStage.ended;
    final session = media.session;
    final since = session == null ? null : callConnectedSince(session);
    final model = _model = callStageOf(
      participants: media.participants,
      selfVideo: media.local.cameraOn,
      pinned: _pinned,
      dismissed: _dismissed,
    );
    final tiles = !ended && model.layout != CallLayout.voice;
    final onSetScreenShare = widget.onSetScreenShare;
    final sharedScreens =
        tiles && media.participants.any((p) => p.hasScreenShare);
    final screensShown = model.spotlight?.isScreenShare ?? false;
    final size = MediaQuery.sizeOf(context);
    final sideConsole =
        tiles && size.height < _sideConsoleHeight && size.width > size.height;
    final banners = _CallBanners(
      status: status,
      media: media,
      // Each tile tells of its own device.
      peer: tiles ? null : _peer,
      peerName: widget.peerName,
      microphoneDenied: widget.microphoneDenied,
      routeRefused: widget.routeRefused,
      onRetry: widget.onRetry,
      onAllowMicrophone: widget.onAllowMicrophone,
      onRetryMicrophone: () => widget.onSetMicrophone(true),
      onRetryCamera: () => widget.onSetCamera(true),
      onRetryScreenShare: onSetScreenShare == null
          ? null
          : () => onSetScreenShare(true),
      onOpenScreenShareSettings: widget.onOpenScreenShareSettings,
    );
    final controls = _CallControls(
      microphoneOn: _microphoneOn,
      cameraOn: _cameraOn,
      screenShareOn: _screenShareOn,
      devices: media.devices,
      compact: sideConsole,
      onSetMicrophone: widget.onSetMicrophone,
      onSetCamera: widget.onSetCamera,
      showScreenShare: widget.canShareScreen && onSetScreenShare != null,
      // A share starts on a connection there is, and stops at any time.
      onSetScreenShare:
          media.phase == CallMediaPhase.connected || _screenShareOn
          ? onSetScreenShare
          : null,
      onUseDevice: widget.onUseDevice,
      microphoneDenied: widget.microphoneDenied,
      onAllowMicrophone: widget.onAllowMicrophone,
      onHangUp: widget.onHangUp,
      systemAudio: widget.systemAudio,
      routes: widget.routes,
      currentRoute: widget.currentRoute,
      onRoute: widget.onRoute,
    );
    final console = CallConsole(
      side: sideConsole,
      child: ended
          ? Center(
              child: FilledButton.tonal(
                autofocus: true,
                onPressed: widget.onClose,
                child: Text(l10n.callClose),
              ),
            )
          : controls,
    );
    final content = tiles
        ? _TilesBody(
            banners: banners,
            sfu: status.failure == null ? media.sfu : null,
            stage: CallVideoStage(
              model: model,
              media: live,
              profileOf: widget.profileOf,
              onTogglePin: _togglePin,
            ),
          )
        : _AxisBody(
            banners: banners,
            stage: _CallStage(
              name: widget.peerName,
              avatarUrl: widget.peerAvatarUrl,
              status: status,
              peer: _peer,
              live: live,
              peerName: widget.isGroup && media.participants.isEmpty
                  ? null
                  : widget.peerName,
              sfu: media.sfu,
              since: since,
            ),
          );

    final platform = theme.platform;
    return CallbackShortcuts(
      bindings: {
        if (!ended) ...{
          primaryShortcut(LogicalKeyboardKey.keyD, platform): () =>
              widget.onSetMicrophone(!_microphoneOn),
          primaryShortcut(LogicalKeyboardKey.keyE, platform): () =>
              widget.onSetCamera(!_cameraOn),
        },
      },
      // Takes focus for the shortcuts without highlighting a button.
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: colorScheme.surface,
          appBar: AppBar(
            backgroundColor: colorScheme.surface,
            surfaceTintColor: Colors.transparent,
            scrolledUnderElevation: 0,
            automaticallyImplyLeading: false,
            leading: IconButton(
              tooltip: l10n.callMinimize,
              icon: const Icon(Icons.keyboard_arrow_down),
              onPressed: widget.onMinimize,
            ),
            title: tiles
                ? _TitleWithStatus(
                    title: widget.roomName,
                    status: status,
                    since: since,
                  )
                : Text(
                    widget.roomName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
            actions: [
              if (sharedScreens)
                IconButton(
                  key: const ValueKey('call-screens-toggle'),
                  tooltip: screensShown
                      ? l10n.callShowEveryone
                      : l10n.callShowScreenShare,
                  icon: Icon(
                    screensShown
                        ? Icons.grid_view
                        : Icons.screen_share_outlined,
                  ),
                  onPressed: () => _showScreens(!screensShown),
                ),
              IconButton(
                tooltip: l10n.callOpenChat,
                icon: const Icon(Icons.chat_outlined),
                onPressed: widget.onOpenChat,
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: sideConsole
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: content),
                    console,
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: content),
                    console,
                  ],
                ),
        ),
      ),
    );
  }
}

/// The banners, then the person on one axis.
class _AxisBody extends StatelessWidget {
  const _AxisBody({required this.banners, required this.stage});

  final Widget banners;
  final Widget stage;

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(child: banners),
        SliverFillRemaining(
          hasScrollBody: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
            child: Center(child: stage),
          ),
        ),
      ],
    );
  }
}

/// The banners, kept from taking the tiles' height, then the tiles, and the
/// SFU under them as the person's axis has it.
class _TilesBody extends StatelessWidget {
  const _TilesBody({
    required this.banners,
    required this.sfu,
    required this.stage,
  });

  final Widget banners;
  final Uri? sfu;
  final Widget stage;

  @override
  Widget build(BuildContext context) {
    final sfu = this.sfu;
    return LayoutBuilder(
      builder: (context, constraints) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: constraints.maxHeight * 0.3),
            child: SingleChildScrollView(child: banners),
          ),
          Expanded(
            child: Padding(padding: const EdgeInsets.all(8), child: stage),
          ),
          if (sfu != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Center(child: _SfuChip(sfu: sfu)),
            ),
        ],
      ),
    );
  }
}

/// The call's name, and where the call is at under it, for when there is no
/// axis to show the latter on.
class _TitleWithStatus extends StatelessWidget {
  const _TitleWithStatus({
    required this.title,
    required this.status,
    required this.since,
  });

  final String title;
  final CallStatus status;
  final DateTime? since;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final small = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final since = this.since;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        if (status.stage == CallStage.inCall && since != null)
          CallDurationText(since: since, style: small)
        else
          Text(
            callStageText(context.l10n, status.stage),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: small,
          ),
      ],
    );
  }
}

/// The SFU the call goes through, which explains itself when tapped.
class _SfuChip extends StatelessWidget {
  const _SfuChip({required this.sfu});

  final Uri sfu;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ActionChip(
      avatar: const Icon(Icons.dns_outlined),
      label: Text(sfuLabel(sfu), overflow: TextOverflow.ellipsis),
      tooltip: l10n.callSfu(sfuLabel(sfu)),
      onPressed: () => unawaited(
        _explain(context, l10n.callSfu(sfuLabel(sfu)), l10n.callSfuExplanation),
      ),
    );
  }
}

/// The person, where the call is at, and the SFU it goes through, on one
/// axis.
class _CallStage extends StatelessWidget {
  const _CallStage({
    required this.name,
    required this.avatarUrl,
    required this.status,
    required this.peer,
    required this.live,
    required this.peerName,
    required this.sfu,
    required this.since,
  });

  final String name;
  final String? avatarUrl;
  final CallStatus status;
  final CallMediaParticipant? peer;

  /// What the speaking ring and the muted line follow.
  final ValueListenable<CallMediaState> live;

  /// `null` for a group call everyone else left.
  final String? peerName;
  final Uri? sfu;
  final DateTime? since;

  @override
  Widget build(BuildContext context) {
    final peer = this.peer;
    final inCall = status.stage == CallStage.inCall;
    final peerTile = peer == null ? null : CallTileId.of(peer);
    return CallMediaSelect<(bool, bool)>(
      media: live,
      select: (state) {
        final view = peerTile == null || !inCall
            ? null
            : callTileViewOf(state, peerTile);
        return (view?.speaking ?? false, view?.muted ?? false);
      },
      builder: (context, speakingAndMuted) => _buildAxis(
        context,
        speaking: speakingAndMuted.$1,
        muted: speakingAndMuted.$2,
      ),
    );
  }

  Widget _buildAxis(
    BuildContext context, {
    required bool speaking,
    required bool muted,
  }) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final stage = status.stage;
    final secondary = theme.textTheme.bodyLarge?.copyWith(
      color: colorScheme.onSurfaceVariant,
    );
    final since = this.since;
    final end = status.end;
    final sfu = this.sfu;
    final peerName = this.peerName ?? '';
    // Who relays the audio matters once there is audio to relay.
    final showsSfu =
        sfu != null &&
        status.failure == null &&
        (stage == CallStage.inCall || stage == CallStage.reconnecting);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        CallAvatar(
          name: name,
          avatarUrl: avatarUrl,
          radius: 60,
          pulsing: callIsReaching(stage),
          speaking: speaking,
        ),
        const SizedBox(height: 24),
        Text(
          name,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.headlineMedium,
        ),
        const SizedBox(height: 6),
        if (stage == CallStage.inCall && since != null)
          CallDurationText(
            since: since,
            style: secondary,
            textAlign: TextAlign.center,
          )
        else
          Text(
            callStageText(l10n, stage),
            style: secondary,
            textAlign: TextAlign.center,
          ),
        if (end != null) ...[
          const SizedBox(height: 4),
          Text(
            switch (end) {
              CallEnd.othersLeft when this.peerName == null =>
                l10n.callEndEveryoneLeft,
              CallEnd.othersLeft => l10n.callEndOthersLeft(peerName),
              CallEnd.removedElsewhere => l10n.callEndRemovedElsewhere,
              CallEnd.slotClosed => l10n.callEndSlotClosed,
              CallEnd.declined => l10n.callEndDeclined(peerName),
              CallEnd.unanswered => l10n.callEndUnanswered,
            },
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
        if (muted) ...[
          const SizedBox(height: 8),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.mic_off,
                size: 18,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Text(
                l10n.callPeerMuted,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ],
        if (showsSfu) ...[const SizedBox(height: 16), _SfuChip(sfu: sfu)],
      ],
    );
  }
}

/// The SFU by its host, and its port where that is not the scheme's.
String sfuLabel(Uri sfu) => sfu.hasPort ? '${sfu.host}:${sfu.port}' : sfu.host;

Future<void> _explain(BuildContext context, String title, String details) =>
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(details),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(MaterialLocalizations.of(context).okButtonLabel),
          ),
        ],
      ),
    );

/// What the user should know about the call, under the app bar: failures
/// with what to do about them, then warnings with what they mean.
class _CallBanners extends StatelessWidget {
  const _CallBanners({
    required this.status,
    required this.media,
    required this.peer,
    required this.peerName,
    required this.microphoneDenied,
    required this.routeRefused,
    required this.onRetry,
    required this.onAllowMicrophone,
    required this.onRetryMicrophone,
    required this.onRetryCamera,
    required this.onRetryScreenShare,
    required this.onOpenScreenShareSettings,
  });

  final CallStatus status;
  final CallMediaState media;

  /// The one other device, whose warnings show here unless it has a tile
  /// to show them on.
  final CallMediaParticipant? peer;
  final String peerName;
  final bool microphoneDenied;
  final bool routeRefused;
  final VoidCallback onRetry;
  final VoidCallback onAllowMicrophone;
  final VoidCallback onRetryMicrophone;
  final VoidCallback onRetryCamera;
  final VoidCallback? onRetryScreenShare;
  final VoidCallback? onOpenScreenShareSettings;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final onRetryScreenShare = this.onRetryScreenShare;
    final onOpenScreenShareSettings = this.onOpenScreenShareSettings;
    final ended = status.stage == CallStage.ended;
    final failure = status.failure;
    final peer = this.peer;
    final unknown = media.participants.where((p) => p.member == null).length;
    // Each in a place of its own, which opens and closes as it comes and
    // goes.
    final banners = <String, Widget?>{
      'failure': failure == null
          ? null
          : _CallBanner(
              icon: Icons.error_outline,
              title: _failureText(context, failure),
              action: (l10n.callRetry, onRetry),
            ),
      'microphone': ended
          ? null
          : microphoneDenied
          ? _CallBanner(
              icon: Icons.mic_off,
              title: l10n.callMicrophoneDenied,
              action: (l10n.callAllowMicrophone, onAllowMicrophone),
            )
          : media.local.microphoneFailed
          ? _CallBanner(
              icon: Icons.mic_off,
              title: l10n.callMicrophoneFailed,
              action: (l10n.callRetry, onRetryMicrophone),
            )
          : null,
      'camera': !ended && media.local.cameraFailed
          ? _CallBanner(
              icon: Icons.videocam_off_outlined,
              title: l10n.callCameraFailed,
              action: (l10n.callRetry, onRetryCamera),
            )
          : null,
      'screen-share': ended
          ? null
          : media.local.screenShareDenied
          ? _CallBanner(
              icon: Icons.stop_screen_share_outlined,
              title: l10n.callScreenShareDenied,
              action: onOpenScreenShareSettings == null
                  ? null
                  : (
                      l10n.callOpenScreenRecordingSettings,
                      onOpenScreenShareSettings,
                    ),
            )
          : media.local.screenShareFailed
          ? _CallBanner(
              icon: Icons.stop_screen_share_outlined,
              title: l10n.callScreenShareFailed,
              action: onRetryScreenShare == null
                  ? null
                  : (l10n.callRetry, onRetryScreenShare),
            )
          : null,
      'route': !ended && routeRefused
          ? _CallBanner(
              icon: Icons.volume_off_outlined,
              title: l10n.callRouteRefused,
            )
          : null,
      'not-encrypted': !ended && media.encrypted == false
          ? _CallBanner(
              icon: Icons.no_encryption_outlined,
              title: l10n.callMediaNotEncrypted,
              details: l10n.callMediaNotEncryptedDetails,
            )
          : null,
      'undecryptable': !ended && peer != null && peer.undecryptable
          ? _CallBanner(
              icon: Icons.lock_outline,
              title: l10n.callPeerUndecryptable(peerName),
            )
          : null,
      'unverified': !ended && peer != null && peer.unverifiedDevice
          ? _CallBanner(
              icon: Icons.gpp_maybe_outlined,
              title: l10n.callPeerUnverified,
              details: l10n.callPeerUnverifiedDetails,
            )
          : null,
      'unknown': !ended && unknown > 0
          ? _CallBanner(
              icon: Icons.help_outline,
              title: l10n.callUnknownParticipants(unknown),
              details: l10n.callUnknownParticipantsDetails,
            )
          : null,
    };
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 600),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final MapEntry(:key, value: banner) in banners.entries)
                MotionReveal(
                  key: ValueKey(key),
                  child: banner == null
                      ? null
                      // Half the gap above and half below each, so that
                      // banners keep their gaps as others come and go.
                      : Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: banner,
                        ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _failureText(BuildContext context, CallFailure failure) {
    final l10n = context.l10n;
    return switch (failure) {
      CallJoinFailure(:final code) => hubErrorCodeMessage(
        l10n,
        l10n.callJoinFailed,
        code,
      ),
      CallMediaFailed(:final failure) => switch (failure) {
        CallMediaFailure.noAudioService => l10n.callNoAudioService,
        CallMediaFailure.session => l10n.callSessionFailed,
        CallMediaFailure.sfuUnreachable => l10n.callSfuUnreachable,
        CallMediaFailure.replaced => l10n.callReplaced,
        CallMediaFailure.media => l10n.callMediaFailed,
      },
    };
  }
}

/// One warning or failure. What it means opens from "Learn more" when there
/// is more to say than the title.
class _CallBanner extends StatelessWidget {
  const _CallBanner({
    required this.icon,
    required this.title,
    this.details,
    this.action,
  });

  final IconData icon;
  final String title;
  final String? details;
  final (String, VoidCallback)? action;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final foreground = colorScheme.onErrorContainer;
    final details = this.details;
    final action =
        this.action ??
        (details == null
            ? null
            : (
                l10n.callLearnMore,
                () => unawaited(_explain(context, title, details)),
              ));

    return Material(
      color: colorScheme.errorContainer,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          16,
          action == null ? 14 : 6,
          action == null ? 16 : 8,
          action == null ? 14 : 6,
        ),
        child: Row(
          children: [
            Icon(icon, size: 20, color: foreground),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                title,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: foreground,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (action != null) ...[
              const SizedBox(width: 8),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: foreground,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: action.$2,
                child: Text(action.$1),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _CallControls extends StatelessWidget {
  const _CallControls({
    required this.microphoneOn,
    required this.cameraOn,
    required this.screenShareOn,
    required this.devices,
    required this.compact,
    required this.onSetMicrophone,
    required this.onSetCamera,
    required this.showScreenShare,
    required this.onSetScreenShare,
    required this.onUseDevice,
    required this.microphoneDenied,
    required this.onAllowMicrophone,
    required this.onHangUp,
    required this.systemAudio,
    required this.routes,
    required this.currentRoute,
    required this.onRoute,
  });

  final bool microphoneOn;
  final bool cameraOn;
  final bool screenShareOn;
  final CallMediaDevices devices;

  /// In a column at the side, without labels.
  final bool compact;
  final ValueChanged<bool> onSetMicrophone;
  final ValueChanged<bool> onSetCamera;
  final bool showScreenShare;

  /// `null` while the button does nothing.
  final ValueChanged<bool>? onSetScreenShare;
  final ValueChanged<MediaDevice> onUseDevice;
  final bool microphoneDenied;
  final VoidCallback onAllowMicrophone;
  final VoidCallback onHangUp;
  final bool systemAudio;
  final List<TelecomRoute> routes;
  final String? currentRoute;
  final ValueChanged<TelecomRoute>? onRoute;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final mobile = switch (Theme.of(context).platform) {
      TargetPlatform.android || TargetPlatform.iOS => true,
      _ => false,
    };
    // Phones turn between their front and back camera; desktops choose
    // from the menu, with the other devices.
    final cameraInMenu = !mobile && devices.videoInputs.isNotEmpty;
    final nextCamera = mobile && cameraOn && devices.videoInputs.length > 1
        ? nextCameraOf(devices)
        : null;
    final audioInMenu =
        devices.listed &&
        ((!systemAudio && devices.choice.audioOutput) ||
            devices.choice.audioInput);
    final size = compact ? 48.0 : 64.0;
    final onSetScreenShare = this.onSetScreenShare;
    RoundCallAction tonal(
      IconData icon,
      String label,
      VoidCallback? onPressed, {
      Key? key,
    }) => RoundCallAction(
      key: key,
      icon: icon,
      label: label,
      background: colorScheme.secondaryContainer,
      foreground: colorScheme.onSecondaryContainer,
      size: size,
      labelled: !compact,
      onPressed: onPressed,
    );

    final actions = <Widget>[
      tonal(
        microphoneOn ? Icons.mic : Icons.mic_off,
        microphoneOn ? l10n.callMute : l10n.callUnmute,
        () => onSetMicrophone(!microphoneOn),
      ),
      tonal(
        cameraOn ? Icons.videocam : Icons.videocam_off,
        cameraOn ? l10n.callCameraOff : l10n.callCameraOn,
        () => onSetCamera(!cameraOn),
      ),
      if (nextCamera != null)
        tonal(
          Icons.flip_camera_android,
          l10n.callSwitchCamera,
          () => onUseDevice(nextCamera),
        ),
      if (systemAudio && routes.length > 1)
        _RouteButton(
          routes: routes,
          currentRoute: currentRoute,
          onRoute: onRoute,
          button: tonal,
        ),
      if (showScreenShare)
        tonal(
          screenShareOn
              ? Icons.stop_screen_share_outlined
              : Icons.screen_share_outlined,
          screenShareOn ? l10n.callStopScreenShare : l10n.callShareScreen,
          onSetScreenShare == null
              ? null
              : () => onSetScreenShare(!screenShareOn),
          key: const ValueKey('call-screen-share'),
        ),
      if (audioInMenu || cameraInMenu)
        _DeviceMenu(
          devices: devices,
          withCameras: cameraInMenu,
          systemAudio: systemAudio,
          onUseDevice: onUseDevice,
          microphoneDenied: microphoneDenied,
          onAllowMicrophone: onAllowMicrophone,
          button: tonal,
        ),
      RoundCallAction(
        icon: Icons.call_end,
        label: l10n.callHangUp,
        background: colorScheme.error,
        foreground: colorScheme.onError,
        size: size,
        labelled: !compact,
        onPressed: onHangUp,
      ),
    ];
    if (compact) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (index, action) in actions.indexed) ...[
            if (index > 0) const SizedBox(height: 8),
            action,
          ],
        ],
      );
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceAround,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [for (final action in actions) Expanded(child: action)],
    );
  }
}

/// The camera after the one in use, in the order the platform lists them,
/// as a phone's button for turning from the front camera to the back.
@visibleForTesting
MediaDevice? nextCameraOf(CallMediaDevices devices) {
  final cameras = devices.videoInputs;
  if (cameras.isEmpty) return null;
  final current = devices.inUse[CallDeviceKind.videoInput]?.deviceId;
  final index = cameras.indexWhere((camera) => camera.deviceId == current);
  return cameras[(index + 1) % cameras.length];
}

typedef _ControlButton = Widget Function(
  IconData icon,
  String label,
  VoidCallback onPressed,
);

/// Where the call plays, of the places a phone's system lists, shown as
/// the one in use. With only the earpiece and the speaker a tap turns to
/// the other; with a headset as well it opens the list.
class _RouteButton extends StatelessWidget {
  const _RouteButton({
    required this.routes,
    required this.currentRoute,
    required this.onRoute,
    required this.button,
  });

  final List<TelecomRoute> routes;
  final String? currentRoute;
  final ValueChanged<TelecomRoute>? onRoute;
  final _ControlButton button;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final current = routes
        .where((route) => route.id == currentRoute)
        .firstOrNull;
    final icon = current == null ? Icons.volume_up : _routeIcon(current.kind);
    final label = current == null
        ? l10n.callAudioDevices
        : _routeName(l10n, current);
    final other = nextRouteOf(routes, currentRoute);
    if (other != null) return button(icon, label, () => onRoute?.call(other));
    return MenuAnchor(
      menuChildren: [
        for (final route in routes)
          MenuItemButton(
            leadingIcon: Icon(_routeIcon(route.kind), size: 20),
            trailingIcon: route.id == currentRoute
                ? const Icon(Icons.check, size: 20)
                : null,
            onPressed: () => onRoute?.call(route),
            child: Text(_routeName(l10n, route)),
          ),
      ],
      builder: (context, controller, _) => CloseMenuOnBack(
        child: button(
          icon,
          label,
          () => controller.isOpen ? controller.close() : controller.open(),
        ),
      ),
    );
  }
}

/// The route a tap turns to from the one in use ([current]): the other of
/// the earpiece and the speaker, when those are all there is. `null` when
/// the user has more to choose from, or the system has yet to tell where
/// the call plays.
@visibleForTesting
TelecomRoute? nextRouteOf(List<TelecomRoute> routes, String? current) {
  const pair = {TelecomRouteKind.earpiece, TelecomRouteKind.speaker};
  if (routes.length != 2 ||
      !pair.containsAll(routes.map((route) => route.kind)) ||
      routes.every((route) => route.id != current)) {
    return null;
  }
  return routes.where((route) => route.id != current).firstOrNull;
}

IconData _routeIcon(TelecomRouteKind kind) => switch (kind) {
  TelecomRouteKind.earpiece => Icons.phone_in_talk,
  TelecomRouteKind.speaker => Icons.volume_up,
  TelecomRouteKind.bluetooth => Icons.bluetooth_audio,
  TelecomRouteKind.wiredHeadset => Icons.headset,
  TelecomRouteKind.streaming => Icons.cast,
  TelecomRouteKind.unknown => Icons.speaker,
};

/// Where the call's audio plays, which microphone it takes and, on
/// desktops, which camera, for the kinds the platform lets the call choose.
/// Each device shows once, after the entry that follows the system where
/// WebRTC lists one. A kind without devices says so rather than leaving
/// its section out, and the microphones give way to asking for access
/// while the user did not allow it, as there is nothing to record from.
class _DeviceMenu extends StatelessWidget {
  const _DeviceMenu({
    required this.devices,
    required this.withCameras,
    required this.systemAudio,
    required this.onUseDevice,
    required this.microphoneDenied,
    required this.onAllowMicrophone,
    required this.button,
  });

  final CallMediaDevices devices;
  final bool withCameras;

  /// The system routes the audio, which the route button is for, so
  /// WebRTC's outputs are not offered.
  final bool systemAudio;
  final ValueChanged<MediaDevice> onUseDevice;
  final bool microphoneDenied;
  final VoidCallback onAllowMicrophone;
  final _ControlButton button;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    Widget title(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Text(
        text,
        style: theme.textTheme.labelMedium?.copyWith(
          color: colorScheme.onSurfaceVariant,
        ),
      ),
    );
    Widget option(MediaDevice device, String label, String? inUse) =>
        MenuItemButton(
          leadingIcon: Icon(
            inUse == device.deviceId
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked,
            size: 20,
          ),
          onPressed: () => onUseDevice(device),
          child: Text(label),
        );
    List<Widget> section(
      String name,
      CallDeviceKind kind, {
      (IconData, String)? none,
    }) {
      final options = devices.optionsOf(kind);
      final inUse = devices.inUse[kind]?.deviceId;
      return [
        title(name),
        if (kind == CallDeviceKind.audioInput && microphoneDenied)
          MenuItemButton(
            leadingIcon: const Icon(Icons.mic_off, size: 20),
            onPressed: onAllowMicrophone,
            child: Text(l10n.callAllowMicrophone),
          )
        else if (options.isEmpty && none != null)
          MenuItemButton(
            leadingIcon: Icon(none.$1, size: 20),
            child: Text(none.$2),
          )
        else ...[
          if (options.system case final system?)
            option(system, l10n.callSystemDevice, inUse),
          for (final device in options.devices)
            option(
              device,
              device.label.isEmpty ? device.deviceId : device.label,
              inUse,
            ),
        ],
      ];
    }

    return MenuAnchor(
      menuChildren: [
        if (!systemAudio && devices.choice.audioOutput)
          ...section(
            l10n.callAudioOutput,
            CallDeviceKind.audioOutput,
            none: (Icons.volume_off, l10n.callNoSpeaker),
          ),
        if (devices.choice.audioInput)
          ...section(
            l10n.callAudioInput,
            CallDeviceKind.audioInput,
            none: (Icons.mic_off, l10n.callNoMicrophone),
          ),
        if (withCameras) ...section(l10n.callCamera, CallDeviceKind.videoInput),
      ],
      builder: (context, controller, _) => CloseMenuOnBack(
        child: button(
          withCameras ? Icons.tune : Icons.volume_up,
          withCameras ? l10n.callDevices : l10n.callAudioDevices,
          () => controller.isOpen ? controller.close() : controller.open(),
        ),
      ),
    );
  }
}

String _routeName(AppLocalizations l10n, TelecomRoute route) =>
    switch (route.kind) {
      TelecomRouteKind.earpiece => l10n.callRouteEarpiece,
      TelecomRouteKind.speaker => l10n.callRouteSpeaker,
      TelecomRouteKind.wiredHeadset => l10n.callRouteWiredHeadset,
      TelecomRouteKind.bluetooth ||
      TelecomRouteKind.streaming ||
      TelecomRouteKind.unknown => route.name,
    };
