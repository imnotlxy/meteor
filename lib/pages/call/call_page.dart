// The screen of the call this device is in: an app bar to minimize it or go
// to the room's chat, banners for what to watch out for, the person on one
// axis with where the call is at, and the controls in a console at the
// bottom. It closes itself once the call is gone, and the minimized call bar
// brings it back while it is not up.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart' show MediaDevice;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/call_media_devices.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';

import 'call_peer.dart';
import 'call_scope.dart';
import 'call_status.dart';
import 'call_widgets.dart';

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
  var _closing = false;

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
    // The tree is locked now, and the call layer listens to the center.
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
    if (active != null) {
      // Answering another call hangs this one up and goes on with that.
      setState(() => _call = active);
      return;
    }
    _closing = true;
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  @override
  Widget build(BuildContext context) {
    final center = _center;
    final call = _call;
    if (center == null || call == null) return const SizedBox.shrink();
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
        roomName: call.room?.name ?? peer.name,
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
        onUseDevice: (device) => unawaited(call.media.useDevice(device)),
      ),
    );
  }
}

/// The call screen's content, for whatever state the call is in.
class CallView extends StatelessWidget {
  const CallView({
    super.key,
    required this.status,
    required this.media,
    required this.roomName,
    required this.peerName,
    this.peerAvatarUrl,
    this.microphoneDenied = false,
    required this.onMinimize,
    required this.onOpenChat,
    required this.onHangUp,
    required this.onClose,
    required this.onRetry,
    required this.onAllowMicrophone,
    required this.onSetMicrophone,
    required this.onUseDevice,
  });

  final CallStatus status;
  final CallMediaState media;
  final String roomName;
  final String peerName;
  final String? peerAvatarUrl;
  final bool microphoneDenied;
  final VoidCallback onMinimize;
  final VoidCallback onOpenChat;
  final VoidCallback onHangUp;
  final VoidCallback onClose;
  final VoidCallback onRetry;
  final VoidCallback onAllowMicrophone;
  final ValueChanged<bool> onSetMicrophone;
  final ValueChanged<MediaDevice> onUseDevice;

  /// The other device, if it has a membership.
  CallMediaParticipant? get _peer =>
      media.participants.where((p) => p.member != null).firstOrNull;

  bool get _microphoneOn => media.local.microphoneWanted && !microphoneDenied;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final ended = status.stage == CallStage.ended;
    final session = media.session;

    return CallbackShortcuts(
      bindings: {
        if (!ended)
          primaryShortcut(
            LogicalKeyboardKey.keyD,
            Theme.of(context).platform,
          ): () =>
              onSetMicrophone(!_microphoneOn),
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
              onPressed: onMinimize,
            ),
            title: Text(roomName, maxLines: 1, overflow: TextOverflow.ellipsis),
            actions: [
              IconButton(
                tooltip: l10n.callOpenChat,
                icon: const Icon(Icons.chat_outlined),
                onPressed: onOpenChat,
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: CustomScrollView(
                  slivers: [
                    SliverToBoxAdapter(
                      child: _CallBanners(
                        status: status,
                        media: media,
                        peer: _peer,
                        peerName: peerName,
                        microphoneDenied: microphoneDenied,
                        onRetry: onRetry,
                        onAllowMicrophone: onAllowMicrophone,
                        onRetryMicrophone: () => onSetMicrophone(true),
                      ),
                    ),
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 24,
                          vertical: 32,
                        ),
                        child: Center(
                          child: _CallStage(
                            name: peerName,
                            avatarUrl: peerAvatarUrl,
                            status: status,
                            peer: _peer,
                            peerName: peerName,
                            sfu: media.sfu,
                            since: session == null
                                ? null
                                : callConnectedSince(session),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              CallConsole(
                child: ended
                    ? Center(
                        child: FilledButton.tonal(
                          autofocus: true,
                          onPressed: onClose,
                          child: Text(l10n.callClose),
                        ),
                      )
                    : _CallControls(
                        microphoneOn: _microphoneOn,
                        devices: media.devices,
                        onSetMicrophone: onSetMicrophone,
                        onUseDevice: onUseDevice,
                        onHangUp: onHangUp,
                      ),
              ),
            ],
          ),
        ),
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
    required this.peerName,
    required this.sfu,
    required this.since,
  });

  final String name;
  final String? avatarUrl;
  final CallStatus status;
  final CallMediaParticipant? peer;
  final String peerName;
  final Uri? sfu;
  final DateTime? since;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final peer = this.peer;
    final stage = status.stage;
    final speaking = stage == CallStage.inCall && (peer?.speaking ?? false);
    final muted =
        stage == CallStage.inCall &&
        peer != null &&
        peer.identity != null &&
        !peer.hasAudio;
    final secondary = theme.textTheme.bodyLarge?.copyWith(
      color: colorScheme.onSurfaceVariant,
    );
    final since = this.since;
    final end = status.end;
    final sfu = this.sfu;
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
        if (showsSfu) ...[
          const SizedBox(height: 16),
          ActionChip(
            avatar: const Icon(Icons.dns_outlined),
            label: Text(sfuLabel(sfu), overflow: TextOverflow.ellipsis),
            tooltip: l10n.callSfu(sfuLabel(sfu)),
            onPressed: () => unawaited(
              _explain(
                context,
                l10n.callSfu(sfuLabel(sfu)),
                l10n.callSfuExplanation,
              ),
            ),
          ),
        ],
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
    required this.onRetry,
    required this.onAllowMicrophone,
    required this.onRetryMicrophone,
  });

  final CallStatus status;
  final CallMediaState media;
  final CallMediaParticipant? peer;
  final String peerName;
  final bool microphoneDenied;
  final VoidCallback onRetry;
  final VoidCallback onAllowMicrophone;
  final VoidCallback onRetryMicrophone;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final ended = status.stage == CallStage.ended;
    final failure = status.failure;
    final peer = this.peer;
    final banners = <Widget>[
      if (failure != null)
        _CallBanner(
          icon: Icons.error_outline,
          title: _failureText(context, failure),
          action: (l10n.callRetry, onRetry),
        ),
      if (!ended && microphoneDenied)
        _CallBanner(
          icon: Icons.mic_off,
          title: l10n.callMicrophoneDenied,
          action: (l10n.callAllowMicrophone, onAllowMicrophone),
        )
      else if (!ended && media.local.microphoneFailed)
        _CallBanner(
          icon: Icons.mic_off,
          title: l10n.callMicrophoneFailed,
          action: (l10n.callRetry, onRetryMicrophone),
        ),
      if (!ended && media.encrypted == false)
        _CallBanner(
          icon: Icons.no_encryption_outlined,
          title: l10n.callMediaNotEncrypted,
          details: l10n.callMediaNotEncryptedDetails,
        ),
      if (!ended && peer != null && peer.undecryptable)
        _CallBanner(
          icon: Icons.lock_outline,
          title: l10n.callPeerUndecryptable(peerName),
        ),
      if (!ended && peer != null && peer.unverifiedDevice)
        _CallBanner(
          icon: Icons.gpp_maybe_outlined,
          title: l10n.callPeerUnverified,
          details: l10n.callPeerUnverifiedDetails,
        ),
    ];
    if (banners.isEmpty) return const SizedBox.shrink();
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 600),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, banner) in banners.indexed) ...[
                if (index > 0) const SizedBox(height: 8),
                banner,
              ],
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
    required this.devices,
    required this.onSetMicrophone,
    required this.onUseDevice,
    required this.onHangUp,
  });

  final bool microphoneOn;
  final CallMediaDevices devices;
  final ValueChanged<bool> onSetMicrophone;
  final ValueChanged<MediaDevice> onUseDevice;
  final VoidCallback onHangUp;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final hasDevices =
        (devices.choice.audioOutput && devices.audioOutputs.isNotEmpty) ||
        (devices.choice.audioInput && devices.audioInputs.isNotEmpty);

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceAround,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: RoundCallAction(
            icon: microphoneOn ? Icons.mic : Icons.mic_off,
            label: microphoneOn ? l10n.callMute : l10n.callUnmute,
            background: colorScheme.secondaryContainer,
            foreground: colorScheme.onSecondaryContainer,
            onPressed: () => onSetMicrophone(!microphoneOn),
          ),
        ),
        if (hasDevices)
          Expanded(
            child: _AudioDeviceMenu(devices: devices, onUseDevice: onUseDevice),
          ),
        Expanded(
          child: RoundCallAction(
            icon: Icons.call_end,
            label: l10n.callHangUp,
            background: colorScheme.error,
            foreground: colorScheme.onError,
            onPressed: onHangUp,
          ),
        ),
      ],
    );
  }
}

/// Where the call's audio plays and which microphone it takes, for the kinds
/// the platform lets the call choose.
class _AudioDeviceMenu extends StatelessWidget {
  const _AudioDeviceMenu({required this.devices, required this.onUseDevice});

  final CallMediaDevices devices;
  final ValueChanged<MediaDevice> onUseDevice;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    List<Widget> section(
      String title,
      CallDeviceKind kind,
      List<MediaDevice> list,
    ) {
      final chosen = devices.chosen[kind]?.deviceId;
      return [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Text(
            title,
            style: theme.textTheme.labelMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        for (final (index, device) in list.indexed)
          MenuItemButton(
            leadingIcon: Icon(
              (chosen == null ? index == 0 : chosen == device.deviceId)
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              size: 20,
            ),
            onPressed: () => onUseDevice(device),
            child: Text(device.label.isEmpty ? device.deviceId : device.label),
          ),
      ];
    }

    return MenuAnchor(
      menuChildren: [
        if (devices.choice.audioOutput && devices.audioOutputs.isNotEmpty)
          ...section(
            l10n.callAudioOutput,
            CallDeviceKind.audioOutput,
            devices.audioOutputs,
          ),
        if (devices.choice.audioInput && devices.audioInputs.isNotEmpty)
          ...section(
            l10n.callAudioInput,
            CallDeviceKind.audioInput,
            devices.audioInputs,
          ),
      ],
      builder: (context, controller, _) => RoundCallAction(
        icon: Icons.volume_up,
        label: l10n.callAudioDevices,
        background: colorScheme.secondaryContainer,
        foreground: colorScheme.onSecondaryContainer,
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }
}
