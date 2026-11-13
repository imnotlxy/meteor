// A call ringing for the account, with who calls and buttons to answer or
// decline: a page of its own on phones, a dialog in the middle of larger
// windows. It fades in while it grows a little, and fades out a step
// faster once the call no longer rings.
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_presence.dart';

import 'call_widgets.dart';

/// How large what comes in is, relative to its size, before it has come.
const _hiddenScale = 0.96;

/// [IncomingCallView] for [call] while it rings, which stays out of reach of
/// pointers and the keyboard while it goes away.
class IncomingCallPresence extends StatelessWidget {
  const IncomingCallPresence({
    super.key,
    required this.call,
    required this.directory,
    required this.fullPage,
    required this.onAnswer,
    required this.onDecline,
  });

  /// `null` while no call rings.
  final IncomingCall? call;
  final CallDirectory directory;
  final bool fullPage;
  final ValueChanged<IncomingCall> onAnswer;

  /// Throws [HubException] when declining failed, which the view tells of.
  final Future<void> Function(IncomingCall call) onDecline;

  @override
  Widget build(BuildContext context) {
    final motion = Motion.of(context);
    final call = this.call;
    return MotionPresence(
      enter: motion.medium1,
      exit: motion.short3,
      transitionBuilder: (shown, child) =>
          _IncomingCallShown(shown: shown, child: child),
      child: call == null
          ? null
          : IncomingCallView(
              key: ValueKey(call.eventId),
              call: call,
              directory: directory,
              fullPage: fullPage,
              onAnswer: () => onAnswer(call),
              onDecline: () => onDecline(call),
            ),
    );
  }
}

/// How far the view has come in, which its backdrop and its content follow
/// in their own ways: the backdrop only fades, so that the content, which
/// also grows, never shows what is behind the page around it.
class _IncomingCallShown extends InheritedWidget {
  const _IncomingCallShown({required this.shown, required super.child});

  final Animation<double> shown;

  static Animation<double> of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_IncomingCallShown>()?.shown ??
      kAlwaysCompleteAnimation;

  @override
  bool updateShouldNotify(_IncomingCallShown oldWidget) =>
      !identical(shown, oldWidget.shown);
}

/// The scale of what comes in as far as [shown] has come.
Animation<double> _scaleOf(Animation<double> shown) =>
    identical(shown, kAlwaysCompleteAnimation)
    ? kAlwaysCompleteAnimation
    : shown.drive(Tween<double>(begin: _hiddenScale, end: 1));

class IncomingCallView extends StatefulWidget {
  const IncomingCallView({
    super.key,
    required this.call,
    required this.directory,
    required this.fullPage,
    required this.onAnswer,
    required this.onDecline,
  });

  final IncomingCall call;
  final CallDirectory directory;

  /// A page that fills the screen, rather than a dialog.
  final bool fullPage;
  final VoidCallback onAnswer;

  /// Throws [HubException] when declining failed, which the view tells of.
  final Future<void> Function() onDecline;

  @override
  State<IncomingCallView> createState() => _IncomingCallViewState();
}

class _IncomingCallViewState extends State<IncomingCallView> {
  RoomMemberProfile? _caller;
  CallRoomInfo? _room;
  var _declining = false;
  HubErrorCode? _declineError;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final call = widget.call;
    try {
      final caller = await widget.directory.member(call.roomId, call.caller);
      if (mounted) setState(() => _caller = caller);
    } on HubException {
      // The caller's user id stands in for the name.
    }
    try {
      final room = await widget.directory.room(call.roomId);
      if (mounted) setState(() => _room = room);
    } on HubException {
      // Without the room's name, the call is told by the caller only.
    }
  }

  Future<void> _decline() async {
    setState(() {
      _declining = true;
      _declineError = null;
    });
    try {
      await widget.onDecline();
    } on HubException catch (error) {
      if (mounted) setState(() => _declineError = error.code);
    } finally {
      if (mounted) setState(() => _declining = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final call = widget.call;
    final name = _caller?.displayName ?? call.caller;
    final room = _room;
    // Meteor answers every call with the microphone only, so a call the
    // caller started with video still comes in as a voice call.
    final kind = l10n.callIncomingVoice;
    final subtitle = room != null && !room.isDirect
        ? '$kind · ${l10n.callIncomingInRoom(room.name)}'
        : kind;
    final declineError = _declineError;
    final details = _CallerDetails(
      name: name,
      avatarUrl: _caller?.avatarUrl ?? room?.avatarUrl,
      subtitle: subtitle,
      error: declineError == null
          ? null
          : hubErrorCodeMessage(l10n, l10n.callDecline, declineError),
      large: widget.fullPage,
    );
    final onDecline = _declining ? null : () => unawaited(_decline());

    return Semantics(
      container: true,
      liveRegion: true,
      label: '$kind, $name',
      child: widget.fullPage
          ? _IncomingCallPage(
              details: details,
              onAnswer: widget.onAnswer,
              onDecline: onDecline,
            )
          : _IncomingCallDialog(
              details: details,
              onAnswer: widget.onAnswer,
              onDecline: onDecline,
            ),
    );
  }
}

class _CallerDetails extends StatelessWidget {
  const _CallerDetails({
    required this.name,
    required this.avatarUrl,
    required this.subtitle,
    required this.error,
    required this.large,
  });

  final String name;
  final String? avatarUrl;
  final String subtitle;
  final String? error;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final error = this.error;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        CallAvatar(
          name: name,
          avatarUrl: avatarUrl,
          radius: large ? 60 : 44,
          pulsing: true,
        ),
        SizedBox(height: large ? 24 : 18),
        Text(
          name,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: large
              ? theme.textTheme.headlineMedium
              : theme.textTheme.headlineSmall,
        ),
        const SizedBox(height: 6),
        Text(
          subtitle,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyLarge?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        if (error != null) ...[
          const SizedBox(height: 12),
          Text(
            error,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.error,
            ),
          ),
        ],
      ],
    );
  }
}

class _IncomingCallPage extends StatelessWidget {
  const _IncomingCallPage({
    required this.details,
    required this.onAnswer,
    required this.onDecline,
  });

  final Widget details;
  final VoidCallback onAnswer;
  final VoidCallback? onDecline;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final shown = _IncomingCallShown.of(context);
    return FadeTransition(
      opacity: shown,
      child: Material(
        color: colorScheme.surface,
        child: ScaleTransition(
          scale: _scaleOf(shown),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SafeArea(
                bottom: false,
                child: SizedBox(
                  height: 64,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(start: 16),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(
                        l10n.callIncomingTitle,
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) => SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minHeight: constraints.maxHeight,
                      ),
                      child: Center(child: details),
                    ),
                  ),
                ),
              ),
              CallConsole(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    RoundCallAction(
                      icon: Icons.call_end,
                      label: l10n.callDecline,
                      background: colorScheme.error,
                      foreground: colorScheme.onError,
                      size: 72,
                      tooltip: false,
                      onPressed: onDecline,
                    ),
                    RoundCallAction(
                      icon: Icons.call,
                      label: l10n.callAnswer,
                      background: colorScheme.primary,
                      foreground: colorScheme.onPrimary,
                      size: 72,
                      tooltip: false,
                      onPressed: onAnswer,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _IncomingCallDialog extends StatelessWidget {
  const _IncomingCallDialog({
    required this.details,
    required this.onAnswer,
    required this.onDecline,
  });

  final Widget details;
  final VoidCallback onAnswer;
  final VoidCallback? onDecline;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final platform = theme.platform;
    final shown = _IncomingCallShown.of(context);
    return Stack(
      children: [
        FadeTransition(
          opacity: shown,
          child: ModalBarrier(
            dismissible: false,
            color: colorScheme.scrim.withValues(alpha: 0.32),
          ),
        ),
        Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ScaleTransition(
              scale: _scaleOf(shown),
              child: FadeTransition(
                opacity: shown,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 360),
                  child: Material(
                    color: colorScheme.surfaceContainerHigh,
                    elevation: 6,
                    shadowColor: colorScheme.shadow,
                    borderRadius: BorderRadius.circular(28),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          details,
                          const SizedBox(height: 24),
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton.tonalIcon(
                                  style: FilledButton.styleFrom(
                                    backgroundColor: colorScheme.errorContainer,
                                    foregroundColor:
                                        colorScheme.onErrorContainer,
                                  ),
                                  onPressed: onDecline,
                                  icon: const Icon(Icons.call_end),
                                  label: Text(l10n.callDecline),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: FilledButton.icon(
                                  onPressed: onAnswer,
                                  icon: const Icon(Icons.call),
                                  label: Text(l10n.callAnswer),
                                ),
                              ),
                            ],
                          ),
                          if (isDesktopPlatform(platform)) ...[
                            const SizedBox(height: 12),
                            Text(
                              l10n.callIncomingShortcuts(
                                primaryShortcutLabel(
                                  'A',
                                  platform,
                                  shift: true,
                                ),
                                primaryShortcutLabel(
                                  'D',
                                  platform,
                                  shift: true,
                                ),
                              ),
                              textAlign: TextAlign.center,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
