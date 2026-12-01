import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/services/presence_store.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/services/account_scope.dart';

/// Rebuilds [builder] whenever [userId]'s presence changes.
class UserPresenceBuilder extends StatelessWidget {
  final String userId;
  final Widget Function(BuildContext context, UserPresence presence) builder;

  const UserPresenceBuilder({
    super.key,
    required this.userId,
    required this.builder,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: context.account.presence.watch(userId),
      builder: (context, presence, _) => builder(context, presence),
    );
  }
}

/// The presence dot. Like Element, only online and idle get one: offline is
/// the resting state of most contacts, and a dot for it would be noise.
class PresenceDot extends StatelessWidget {
  final PresenceState state;
  final double size;

  /// Separates the dot from an avatar it overlaps.
  final Color? borderColor;

  const PresenceDot({
    super.key,
    required this.state,
    required this.size,
    this.borderColor,
  });

  static bool isShownFor(PresenceState state) =>
      state == PresenceState.online || state == PresenceState.unavailable;

  @override
  Widget build(BuildContext context) {
    final colors = PresenceColors.of(context);
    final color = switch (state) {
      PresenceState.online => colors.online,
      PresenceState.unavailable => colors.idle,
      PresenceState.offline || PresenceState.unknown => null,
    };
    if (color == null) {
      return const SizedBox.shrink();
    }
    final borderColor = this.borderColor;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: borderColor == null
            ? null
            : Border.all(color: borderColor, width: size / 6),
      ),
    );
  }
}

/// "Online", "Idle", "Last seen 5 min ago" and, if [withStatusMessage], the
/// status message. Empty for unknown presence.
class PresenceStatusText extends StatelessWidget {
  final UserPresence presence;
  final TextStyle? style;
  final bool withStatusMessage;
  final int maxLines;
  final TextAlign? textAlign;

  const PresenceStatusText({
    super.key,
    required this.presence,
    this.style,
    this.withStatusMessage = true,
    this.maxLines = 1,
    this.textAlign,
  });

  @override
  Widget build(BuildContext context) {
    if (!presence.isKnown) {
      return const SizedBox.shrink();
    }
    // Only a last-seen time goes stale, so only it subscribes to the clock.
    if (presence.state != PresenceState.offline ||
        presence.lastActive == null) {
      return _buildText(context, DateTime.now());
    }
    return ValueListenableBuilder(
      valueListenable: PresenceClock.instance,
      builder: (context, now, _) => _buildText(context, now),
    );
  }

  Widget _buildText(BuildContext context, DateTime now) {
    final l10n = context.l10n;
    final label = withStatusMessage
        ? presence.summary(l10n, now)
        : presence.stateLabel(l10n, now);
    return Text(
      label ?? '',
      maxLines: maxLines,
      overflow: TextOverflow.ellipsis,
      textAlign: textAlign,
      style: style,
    );
  }
}
