import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';

/// Who a call is with, as the call screens name and show them.
class CallPeer {
  const CallPeer({required this.name, this.avatarUrl});

  final String name;
  final String? avatarUrl;
}

/// Builds with the state of [call] and its media, and whom it is with: the
/// room in a direct chat, else the first other participant, whose profile is
/// looked up once per user.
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
      listenable: Listenable.merge([call, call.media.state]),
      builder: (context, _) {
        final media = call.media.state.value;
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
      },
    );
  }
}
