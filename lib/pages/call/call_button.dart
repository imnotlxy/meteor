// The call buttons of a room's header: start or join the room's call with
// or without the camera, go back to it, or tell why there is no calling
// here, and let admins and moderators open the room for calls.
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import 'call_scope.dart';
import 'call_status.dart';

/// Nothing while calls are off, without a [CallScope], until the room's call
/// is known, or where the homeserver has no calls: unlike the rooms not open
/// for calls, there is nothing the user could do about that.
class CallButton extends StatefulWidget {
  const CallButton({super.key, required this.roomId});

  final String roomId;

  @override
  State<CallButton> createState() => _CallButtonState();
}

class _CallButtonState extends State<CallButton> {
  CallScope? _scope;
  CallSession? _session;
  StreamSubscription<CallSession>? _updates;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = CallScope.maybeOf(context);
    if (scope?.center == _scope?.center) {
      _scope = scope;
      return;
    }
    _scope = scope;
    unawaited(_follow());
  }

  @override
  void didUpdateWidget(covariant CallButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId) unawaited(_follow());
  }

  @override
  void dispose() {
    unawaited(_updates?.cancel());
    super.dispose();
  }

  Future<void> _follow() async {
    await _updates?.cancel();
    _updates = null;
    _session = null;
    final link = _scope?.center.link;
    if (link == null) return;
    final roomId = widget.roomId;
    final updates = link.sessions
        .where((session) => session.roomId == roomId)
        .listen(_onSession);
    _updates = updates;
    // What arrives while the session loads is newer than it.
    updates.pause();
    try {
      final session = await link.session(roomId);
      if (_updates == updates) _onSession(session);
    } on HubException {
      // The button stays away until the room's call is told of.
    } finally {
      updates.resume();
    }
  }

  void _onSession(CallSession session) {
    if (!mounted) return;
    setState(() => _session = session);
  }

  Future<void> _press(CallEntry entry, {bool video = false}) async {
    final scope = _scope;
    if (scope == null) return;
    await enterCallAs(context, scope, widget.roomId, entry, video: video);
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    final scope = _scope;
    if (scope == null || !scope.offersCalls || session == null) {
      return const SizedBox.shrink();
    }
    final entry = callEntryOf(session);
    if (entry == CallEntry.noSfu) return const SizedBox.shrink();
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final (icon, tooltip, color) = switch (entry) {
      CallEntry.inCall => (
        Icons.phone_in_talk,
        l10n.callReturn,
        colorScheme.primary,
      ),
      CallEntry.join => (Icons.call, l10n.callJoin, colorScheme.primary),
      CallEntry.start ||
      CallEntry.openSlot => (Icons.call_outlined, l10n.callStartVoice, null),
      CallEntry.notOpened ||
      CallEntry.keptOut ||
      CallEntry.unknownEncryption ||
      CallEntry.noSfu => (
        Icons.phone_disabled_outlined,
        l10n.callStartVoice,
        colorScheme.onSurfaceVariant,
      ),
    };
    final voice = IconButton(
      icon: Icon(icon, color: color),
      tooltip: tooltip,
      onPressed: () => unawaited(_press(entry)),
    );
    final video = switch (entry) {
      CallEntry.start ||
      CallEntry.openSlot => (Icons.videocam_outlined, l10n.callStartVideo),
      CallEntry.join => (Icons.videocam_outlined, l10n.callJoinVideo),
      _ => null,
    };
    if (video == null) return voice;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: Icon(video.$1),
          tooltip: video.$2,
          onPressed: () => unawaited(_press(entry, video: true)),
        ),
        voice,
      ],
    );
  }
}

class _OpenCallSlotDialog extends StatefulWidget {
  const _OpenCallSlotDialog({required this.open});

  final Future<CallSlotOpened> Function() open;

  @override
  State<_OpenCallSlotDialog> createState() => _OpenCallSlotDialogState();
}

class _OpenCallSlotDialogState extends State<_OpenCallSlotDialog> {
  var _opening = false;
  HubErrorCode? _error;
  var _failed = false;

  Future<void> _open() async {
    setState(() {
      _opening = true;
      _failed = false;
    });
    try {
      await widget.open();
      if (mounted) Navigator.of(context).pop(true);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _opening = false;
        _failed = true;
        _error = error.code;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(l10n.callOpenSlotTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.callOpenSlotBody),
          MotionReveal(
            pace: RevealPace.strip,
            child: _failed
                ? Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      hubErrorCodeMessage(
                        l10n,
                        l10n.callOpenSlotFailed,
                        _error,
                      ),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  )
                : null,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: _opening ? null : () => unawaited(_open()),
          child: Text(l10n.callOpenSlotAction),
        ),
      ],
    );
  }
}

class _CallUnavailableDialog extends StatelessWidget {
  const _CallUnavailableDialog({required this.entry});

  final CallEntry entry;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.callUnavailableTitle),
      content: Text(switch (entry) {
        CallEntry.keptOut => l10n.callKeptOut,
        CallEntry.unknownEncryption => l10n.callUnknownEncryption,
        CallEntry.noSfu => l10n.callNoSfu,
        _ => l10n.callNotOpened,
      }),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).okButtonLabel),
        ),
      ],
    );
  }
}

/// Starts, joins or goes back to the room's call the way the room's call
/// button would, asking about the room's call first.
Future<void> enterCall(
  BuildContext context,
  String roomId, {
  bool video = false,
}) async {
  final scope = CallScope.maybeOf(context);
  if (scope == null) return;
  final CallSession session;
  try {
    session = await scope.center.link.session(roomId);
  } on HubException {
    // Without the room's call there is nothing to start; the room's own
    // call button tells why.
    return;
  }
  if (!context.mounted) return;
  await enterCallAs(context, scope, roomId, callEntryOf(session), video: video);
}

/// What pressing a call button of [entry] does: start, join or go back to
/// the call, open the room for calls first, or tell why there is no call.
Future<void> enterCallAs(
  BuildContext context,
  CallScope scope,
  String roomId,
  CallEntry entry, {
  bool video = false,
}) async {
  final center = scope.center;
  switch (entry) {
    case CallEntry.start || CallEntry.join || CallEntry.inCall:
      unawaited(center.call(roomId, video: video));
      scope.showCallScreen();
    case CallEntry.openSlot:
      final opened = await showDialog<bool>(
        context: context,
        builder: (_) =>
            _OpenCallSlotDialog(open: () => center.openSlot(roomId)),
      );
      if (opened != true) return;
      unawaited(center.call(roomId, video: video));
      scope.showCallScreen();
    case CallEntry.notOpened ||
        CallEntry.keptOut ||
        CallEntry.unknownEncryption ||
        CallEntry.noSfu:
      await showDialog<void>(
        context: context,
        builder: (_) => _CallUnavailableDialog(entry: entry),
      );
  }
}
