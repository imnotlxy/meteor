import 'package:material_ui/material_ui.dart';

import 'package:meteor/l10n/l10n.dart';

/// More show as "99+".
const maxShownNewMessageCount = 99;

/// The gap between the buttons over the timeline and its corner.
const double jumpButtonGap = 16;

/// A small floating action button and the gap above it.
const double jumpButtonStep = 40 + 12;

/// Fades one of the buttons over the timeline in and out. While gone it takes
/// no taps and reads as nothing to assistive technology.
class _JumpButtonVisibility extends StatelessWidget {
  final bool isShown;
  final Widget child;

  const _JumpButtonVisibility({required this.isShown, required this.child});

  @override
  Widget build(BuildContext context) {
    final duration = _jumpButtonDuration(context);
    return AnimatedScale(
      scale: isShown ? 1 : 0.85,
      duration: duration,
      curve: Curves.easeOutCubic,
      child: AnimatedOpacity(
        opacity: isShown ? 1 : 0,
        duration: duration,
        curve: Curves.easeOutCubic,
        child: IgnorePointer(
          ignoring: !isShown,
          child: ExcludeSemantics(excluding: !isShown, child: child),
        ),
      ),
    );
  }
}

Duration _jumpButtonDuration(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : const Duration(milliseconds: 160);

/// Leads to the room's oldest unread mention the user has not jumped to yet,
/// counting those left, above the [buttonsBelow] other buttons that show.
class UnreadMentionsButton extends StatelessWidget {
  final int count;
  final int buttonsBelow;
  final Object heroTag;
  final VoidCallback onPressed;

  const UnreadMentionsButton({
    super.key,
    required this.count,
    required this.buttonsBelow,
    required this.heroTag,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final isShown = count > 0;
    return AnimatedPositionedDirectional(
      duration: _jumpButtonDuration(context),
      curve: Curves.easeOutCubic,
      end: jumpButtonGap,
      bottom: jumpButtonGap + buttonsBelow * jumpButtonStep,
      child: _JumpButtonVisibility(
        isShown: isShown,
        child: Badge(
          isLabelVisible: isShown,
          backgroundColor: colorScheme.primary,
          textColor: colorScheme.onPrimary,
          label: Text(
            count > maxShownNewMessageCount
                ? '$maxShownNewMessageCount+'
                : '$count',
            semanticsLabel: l10n.chatRoomUnreadMentionCount(count),
          ),
          child: FloatingActionButton.small(
            heroTag: heroTag,
            tooltip: l10n.chatRoomNextUnreadMention,
            onPressed: onPressed,
            child: const Icon(Icons.alternate_email),
          ),
        ),
      ),
    );
  }
}

/// Leads back to where the last jump left off, which may be anywhere in the
/// history, so it looks unlike the button to the newest messages below it.
class JumpBackButton extends StatelessWidget {
  final bool isShown;
  final Object heroTag;
  final VoidCallback onPressed;

  const JumpBackButton({
    super.key,
    required this.isShown,
    required this.heroTag,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return _JumpButtonVisibility(
      isShown: isShown,
      child: FloatingActionButton.small(
        heroTag: heroTag,
        tooltip: isShown ? context.l10n.chatRoomJumpBack : null,
        onPressed: onPressed,
        backgroundColor: colorScheme.tertiaryContainer,
        foregroundColor: colorScheme.onTertiaryContainer,
        child: const Icon(Icons.undo),
      ),
    );
  }
}

/// Leads to the newest messages and counts those from others that arrived
/// below what the user has read.
class JumpToBottomButton extends StatelessWidget {
  final bool isShown;
  final int newMessageCount;
  final Object heroTag;
  final String tooltip;
  final VoidCallback onPressed;

  const JumpToBottomButton({
    super.key,
    required this.isShown,
    required this.newMessageCount,
    required this.heroTag,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    return _JumpButtonVisibility(
      isShown: isShown,
      child: Badge(
        isLabelVisible: newMessageCount > 0,
        backgroundColor: colorScheme.primary,
        textColor: colorScheme.onPrimary,
        label: newMessageCount > maxShownNewMessageCount
            ? Text(
                '$maxShownNewMessageCount+',
                semanticsLabel: l10n.chatRoomManyNewMessages,
              )
            : Text(
                '$newMessageCount',
                semanticsLabel: l10n.chatRoomNewMessageCount(newMessageCount),
              ),
        child: FloatingActionButton.small(
          heroTag: heroTag,
          tooltip: tooltip,
          onPressed: onPressed,
          child: const Icon(Icons.arrow_downward),
        ),
      ),
    );
  }
}
