import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/call_media_devices.dart';

import 'call_media_select.dart';
import 'call_stage_model.dart';

/// Who a call is with, as the call screens name and show them.
class CallPeer {
  const CallPeer({required this.name, this.avatarUrl});

  final String name;
  final String? avatarUrl;
}

/// Builds with the state of [call] and its media, and whom it is with: the
/// room in a direct chat, else the first other participant, whose profile is
/// looked up once per user. It builds again only when [CallScreenSummary]
/// changes, so what follows who speaks has to listen to the media itself.
class CallPeerBuilder extends StatefulWidget {
  const CallPeerBuilder({
    super.key,
    required this.call,
    required this.directory,
    required this.builder,
  });

  final ActiveCall call;
  final CallDirectory directory;
  final Widget Function(
    BuildContext context,
    CallPeer peer,
    CallMediaState media,
  )
  builder;

  @override
  State<CallPeerBuilder> createState() => _CallPeerBuilderState();
}

class _CallPeerBuilderState extends State<CallPeerBuilder> {
  RoomMemberProfile? _profile;
  String? _profileUserId;

  @override
  void didUpdateWidget(CallPeerBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.call != widget.call) {
      _profile = null;
      _profileUserId = null;
    }
  }

  void _lookUp(String? userId) {
    if (userId == null || userId == _profileUserId) return;
    _profileUserId = userId;
    _profile = null;
    final call = widget.call;
    unawaited(() async {
      try {
        final profile = await widget.directory.member(call.roomId, userId);
        if (mounted && _profileUserId == userId && widget.call == call) {
          setState(() => _profile = profile);
        }
      } on Exception {
        // The user id stands in for the name.
      }
    }());
  }

  @override
  Widget build(BuildContext context) {
    final call = widget.call;
    return ListenableBuilder(
      listenable: call,
      builder: (context, _) => CallMediaSelect<CallScreenSummary>(
        media: call.media.state,
        select: CallScreenSummary.new,
        builder: (context, summary) => _build(context, summary.state),
      ),
    );
  }

  Widget _build(BuildContext context, CallMediaState media) {
    final call = widget.call;
    final session = media.session;
    final userId = session == null
        ? null
        : othersIn(session).firstOrNull?.userId;
    _lookUp(userId);
    final room = call.room;
    final profile = userId == null ? null : _profile;
    final peer = room != null && room.isDirect
        ? CallPeer(name: room.name, avatarUrl: room.avatarUrl)
        : CallPeer(
            name: profile?.displayName ?? userId ?? room?.name ?? '',
            avatarUrl: profile?.avatarUrl ?? room?.avatarUrl,
          );
    return widget.builder(context, peer, media);
  }
}

/// What the call screens show of the media, `==` while they would look the
/// same but for what tiles and speaking rings follow by themselves: who
/// speaks, mutes and video frames.
class CallScreenSummary {
  CallScreenSummary(this.state);

  final CallMediaState state;

  static List<Object> _participants(CallMediaState state) => [
    for (final p in state.participants)
      (
        CallTileId.of(p),
        p.member?.userId,
        p.identity != null,
        p.hasVideo,
        p.hasScreenShare,
        p.unverifiedDevice,
        p.undecryptable,
      ),
  ];

  static List<Object> _local(CallMediaLocal local) => [
    local.microphoneWanted,
    local.cameraWanted,
    local.microphoneOn,
    local.cameraOn,
    local.microphoneFailed,
    local.cameraFailed,
    local.screenShareOn,
    local.screenShareFailed,
    local.screenShareDenied,
  ];

  static List<Object?> _devices(CallMediaDevices devices) => [
    for (final list in [
      devices.audioInputs,
      devices.videoInputs,
      devices.audioOutputs,
    ]) ...[
      list.length,
      for (final device in list) (device.deviceId, device.label),
    ],
    for (final kind in CallDeviceKind.values) devices.chosen[kind]?.deviceId,
    for (final kind in CallDeviceKind.values) devices.inUse[kind]?.deviceId,
    devices.choice.audioInput,
    devices.choice.audioOutput,
    devices.choice.systemAudioFirst,
  ];

  @override
  bool operator ==(Object other) {
    if (other is! CallScreenSummary) return false;
    final a = state;
    final b = other.state;
    return a.phase == b.phase &&
        a.failure == b.failure &&
        identical(a.session, b.session) &&
        a.encrypted == b.encrypted &&
        a.sfu == b.sfu &&
        listEquals(_local(a.local), _local(b.local)) &&
        listEquals(_devices(a.devices), _devices(b.devices)) &&
        listEquals(_participants(a), _participants(b));
  }

  @override
  int get hashCode => Object.hash(state.phase, state.session);
}
