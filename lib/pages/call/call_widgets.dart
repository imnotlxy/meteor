// Pieces the call screen, the incoming call and the minimized call bar share,
// so that the three look like one thing in their different places.
import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/avatar.dart';

import 'call_status.dart';

/// The person a call is with. While the call has not reached them, rings
/// spread out from the avatar; once it has, a ring in [speakingColor] shows
/// while they speak.
class CallAvatar extends StatefulWidget {
  const CallAvatar({
    super.key,
    required this.name,
    this.avatarUrl,
    required this.radius,
    this.pulsing = false,
    this.speaking = false,
    this.speakingColor,
  });

  final String name;
  final String? avatarUrl;
  final double radius;
  final bool pulsing;
  final bool speaking;

  /// The primary color, unless the avatar sits on another surface.
  final Color? speakingColor;

  @override
  State<CallAvatar> createState() => _CallAvatarState();
}

class _CallAvatarState extends State<CallAvatar>
    with SingleTickerProviderStateMixin {
  // Made only once the rings move, so a still avatar never has a ticker.
  AnimationController? _pulse;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _followPulsing();
  }

  @override
  void didUpdateWidget(CallAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    _followPulsing();
  }

  void _followPulsing() {
    final animate = widget.pulsing && !Motion.of(context).isReduced;
    if (animate) {
      final pulse = _pulse ??= AnimationController(
        vsync: this,
        duration: Motion.ringingLoop,
      );
      if (!pulse.isAnimating) unawaited(pulse.repeat());
    } else if (_pulse case final pulse? when pulse.isAnimating) {
      pulse
        ..stop()
        ..value = 0;
    }
  }

  @override
  void dispose() {
    _pulse?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final ringWidth = math.max(2.0, widget.radius / 15);
    final avatar = AnimatedContainer(
      duration: Motion.of(context).short3,
      padding: EdgeInsets.all(ringWidth),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          width: ringWidth,
          color: widget.speaking
              ? widget.speakingColor ?? colorScheme.primary
              : Colors.transparent,
        ),
      ),
      child: Avatar(
        name: widget.name,
        avatarUrl: widget.avatarUrl,
        radius: widget.radius,
      ),
    );
    if (!widget.pulsing) return avatar;
    return CustomPaint(
      painter: _PulsePainter(
        progress: _pulse ?? kAlwaysDismissedAnimation,
        color: colorScheme.primaryContainer,
        radius: widget.radius,
      ),
      child: avatar,
    );
  }
}

/// Two rings, half a period apart, that grow from the avatar's edge and fade.
class _PulsePainter extends CustomPainter {
  _PulsePainter({
    required this.progress,
    required this.color,
    required this.radius,
  }) : super(repaint: progress);

  final Animation<double> progress;
  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final animating = progress.value > 0;
    for (final offset in const [0.0, 0.5]) {
      // Without motion, a single still ring shows the call is ringing.
      final t = animating ? (progress.value + offset) % 1 : 0.25;
      if (!animating && offset > 0) break;
      final paint = Paint()
        ..color = color.withValues(alpha: color.a * 0.7 * (1 - t));
      canvas.drawCircle(center, radius * (1 + 0.55 * t), paint);
    }
  }

  @override
  bool shouldRepaint(_PulsePainter oldDelegate) =>
      progress != oldDelegate.progress ||
      color != oldDelegate.color ||
      radius != oldDelegate.radius;
}

/// A round call control with its label under it; the label takes taps too.
class RoundCallAction extends StatelessWidget {
  const RoundCallAction({
    super.key,
    required this.icon,
    required this.label,
    required this.background,
    required this.foreground,
    required this.onPressed,
    this.size = 64,
    this.tooltip = true,
    this.labelled = true,
  });

  final IconData icon;
  final String label;
  final Color background;
  final Color foreground;
  final VoidCallback? onPressed;
  final double size;

  /// Off where no overlay is above the button to show one in.
  final bool tooltip;

  /// Off where there is no room for the label; the tooltip still tells it.
  final bool labelled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final button = IconButton.filled(
      iconSize: size * 0.44,
      style: IconButton.styleFrom(
        fixedSize: Size.square(size),
        backgroundColor: background,
        foregroundColor: foreground,
      ),
      tooltip: tooltip ? label : null,
      onPressed: onPressed,
      icon: Icon(icon, semanticLabel: tooltip ? null : label),
    );
    if (!labelled) return button;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        button,
        const SizedBox(height: 8),
        ExcludeSemantics(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onPressed,
            child: Text(
              label,
              textAlign: TextAlign.center,
              // A headset goes by the name its maker gave it.
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// The rounded block at the bottom of the call screens that holds the
/// controls, or at their end side where [side] leaves the height to what is
/// above them, as on a phone turned sideways.
class CallConsole extends StatelessWidget {
  const CallConsole({super.key, required this.child, this.side = false});

  final Widget child;
  final bool side;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.surfaceContainer;
    if (side) {
      return Material(
        color: color,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadiusDirectional.horizontal(
            start: Radius.circular(28),
          ),
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Center(child: child),
          ),
        ),
      );
    }
    return Material(
      color: color,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 24),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// How long the call has gone on, counting up each second, put into words
/// by [format] if given.
class CallDurationText extends StatefulWidget {
  const CallDurationText({
    super.key,
    required this.since,
    this.style,
    this.format,
    this.textAlign,
  });

  final DateTime since;
  final TextStyle? style;
  final String Function(String duration)? format;
  final TextAlign? textAlign;

  @override
  State<CallDurationText> createState() => _CallDurationTextState();
}

class _CallDurationTextState extends State<CallDurationText> {
  late final Timer _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _ticker.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final elapsed = DateTime.now().difference(widget.since);
    final duration = formatCallDuration(
      elapsed.isNegative ? Duration.zero : elapsed,
    );
    return Text(
      widget.format?.call(duration) ?? duration,
      textAlign: widget.textAlign,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: (widget.style ?? const TextStyle()).copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}

/// `m:ss`, or `h:mm:ss` from an hour on.
String formatCallDuration(Duration duration) {
  String two(int n) => n.toString().padLeft(2, '0');
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60);
  final seconds = duration.inSeconds.remainder(60);
  return hours > 0
      ? '$hours:${two(minutes)}:${two(seconds)}'
      : '$minutes:${two(seconds)}';
}

/// Where the call is at, in the words the status line uses before the call
/// has a duration to show.
String callStageText(AppLocalizations l10n, CallStage stage) => switch (stage) {
  CallStage.connecting || CallStage.inCall => l10n.callConnecting,
  CallStage.ringing => l10n.callCalling,
  CallStage.waiting => l10n.callWaiting,
  CallStage.reconnecting => l10n.callReconnecting,
  CallStage.failed => l10n.callJoinFailed,
  CallStage.ended => l10n.callEnded,
};

/// Stages in which the call has not reached anybody yet.
bool callIsReaching(CallStage stage) =>
    stage == CallStage.connecting ||
    stage == CallStage.ringing ||
    stage == CallStage.waiting;
