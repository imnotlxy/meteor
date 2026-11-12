part of 'message_bubble.dart';

/// The quick reaction pill of the message context menu: the most used
/// emoji, filled up with the defaults. Pops the picked
/// emoji as a [MessageMenuReaction], or [MessageMenuMoreReactions] to open
/// the full picker.
class _QuickReactionMenuRow extends StatelessWidget {
  final EmojiSkinTone skinTone;
  final bool Function(String emoji) isReactionPending;

  static const _buttonSize = 36.0;

  const _QuickReactionMenuRow({
    required this.skinTone,
    required this.isReactionPending,
  });

  @override
  Widget build(BuildContext context) {
    final preferences = EmojiPreferences.instance;
    return ValueListenableBuilder(
      valueListenable: preferences.recentEmoji,
      builder: (context, _, _) =>
          _buildRow(context, preferences.quickReactions(skinTone: skinTone)),
    );
  }

  Widget _buildRow(BuildContext context, List<String> reactions) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        for (final emoji in reactions)
          EmojiButton(
            emoji: emoji,
            size: _buttonSize,
            enabled: !isReactionPending(emoji),
            onPressed: () =>
                Navigator.of(context).pop(MessageMenuReaction(emoji)),
          ),
        IconButton(
          tooltip: context.l10n.messageMoreEmojis,
          iconSize: 20,
          constraints: const BoxConstraints.tightFor(
            width: _buttonSize,
            height: _buttonSize,
          ),
          padding: EdgeInsets.zero,
          style: const ButtonStyle(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: const Icon(Icons.add_reaction_outlined),
          onPressed: () =>
              Navigator.of(context).pop(const MessageMenuMoreReactions()),
        ),
      ],
    );
  }
}

/// Reaction picker with the user's own emoji, a tab of custom emoji from
/// the available image packs, and the Unicode emoji groups. Pops the picked
/// one as a [MessageMenuReaction].
class _EmojiPickerMenu extends StatelessWidget {
  final String roomId;
  final bool Function(String emoji) isReactionPending;

  const _EmojiPickerMenu({
    required this.roomId,
    required this.isReactionPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final settings = AppSettingsScope.maybeOf(context);
    return SizedBox(
      width: 380,
      height: 460,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 0),
            child: Row(
              children: [
                Icon(Icons.add_reaction_outlined, color: colorScheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    context.l10n.messageReactWithEmoji,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: colorScheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: EmojiPicker(
              customEmoji: settings?.customEmoji,
              recentEmoji: EmojiPreferences.instance.recentEmoji,
              skinTone: settings?.emojiSkinTone ?? EmojiSkinTone.none,
              isEnabled: (emoji) => !isReactionPending(emoji),
              onSelected: (emoji) =>
                  Navigator.of(context).pop(MessageMenuReaction(emoji)),
              extraTab: EmojiPickerTab(
                icon: Icons.image_outlined,
                label: context.l10n.messageCustomEmojiTab,
                child: ReactionEmoticonPicker(
                  roomId: roomId,
                  isReactionPending: isReactionPending,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The reactions to a message, each as a chip, or nothing while there are
/// none. A reaction that is added while the message is shown grows into
/// place and one that is taken back shrinks away; those the message comes
/// with are simply there.
class _MessageReactionChips extends StatefulWidget {
  final String roomId;
  final List<ChatMessageReaction> reactions;
  final double chatFontScale;
  final WrapAlignment alignment;
  final bool Function(String emoji) isReactionPending;
  final void Function(String key, {String? shortcode}) onReact;
  final ValueChanged<String> onOpenProfile;

  /// The message's reactions as they change, for the list of who reacted
  /// to follow while open.
  final ValueListenable<List<ChatMessageReaction>?> Function() watchReactions;

  const _MessageReactionChips({
    required this.roomId,
    required this.reactions,
    required this.chatFontScale,
    required this.alignment,
    required this.isReactionPending,
    required this.onReact,
    required this.onOpenProfile,
    required this.watchReactions,
  });

  @override
  State<_MessageReactionChips> createState() => _MessageReactionChipsState();
}

/// A chip on screen: a reaction of the message, or one that was taken back
/// and is still leaving.
class _ShownReaction {
  _ShownReaction(this.reaction);

  ChatMessageReaction reaction;

  /// Null while the chip rests, which is nearly always.
  AnimationController? transition;
  bool isLeaving = false;

  Animation<double> get opacity => transition ?? kAlwaysCompleteAnimation;
}

class _MessageReactionChipsState extends State<_MessageReactionChips>
    with TickerProviderStateMixin {
  static final Tween<double> _scale = Tween<double>(begin: 0.8, end: 1);

  late List<_ShownReaction> _shown = [
    for (final reaction in widget.reactions) _ShownReaction(reaction),
  ];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      _endTransitions();
    }
  }

  /// Puts every chip where it was going, for when motion is reduced while
  /// some are on their way.
  void _endTransitions() {
    for (final shown in _shown) {
      _settle(shown);
    }
    _shown.removeWhere((shown) => shown.isLeaving);
  }

  @override
  void didUpdateWidget(_MessageReactionChips oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.reactions, widget.reactions)) {
      return;
    }
    final motion = Motion.of(context);
    final previous = {for (final shown in _shown) shown.reaction.key: shown};
    final next = <_ShownReaction>[];
    for (final reaction in widget.reactions) {
      final shown = previous.remove(reaction.key);
      if (shown == null) {
        next.add(_enter(_ShownReaction(reaction), motion));
      } else {
        shown.reaction = reaction;
        next.add(shown.isLeaving ? _enter(shown, motion) : shown);
      }
    }
    for (final (index, shown) in _shown.indexed) {
      if (!previous.containsKey(shown.reaction.key)) {
        continue;
      }
      // One that is leaving already goes on as it was: what else changes
      // meanwhile gives it no more time.
      if (shown.isLeaving || _leave(shown, motion)) {
        next.insert(math.min(index, next.length), shown);
      }
    }
    _shown = next;
  }

  _ShownReaction _enter(_ShownReaction shown, Motion motion) {
    shown.isLeaving = false;
    if (motion.isReduced) {
      _settle(shown);
      return shown;
    }
    final transition = shown.transition ??= AnimationController(vsync: this);
    unawaited(
      transition
          .animateTo(1, duration: motion.short3, curve: Motion.enter)
          .whenComplete(() => _onTransitionEnded(shown, transition)),
    );
    return shown;
  }

  /// Whether the chip stays on screen to leave.
  bool _leave(_ShownReaction shown, Motion motion) {
    shown.isLeaving = true;
    if (motion.isReduced) {
      _settle(shown);
      return false;
    }
    final transition = shown.transition ??= AnimationController(
      vsync: this,
      value: 1,
    );
    unawaited(
      transition
          .animateBack(0, duration: motion.short2, curve: Motion.exit)
          .whenComplete(() => _onTransitionEnded(shown, transition)),
    );
    return true;
  }

  void _settle(_ShownReaction shown) {
    shown.transition?.dispose();
    shown.transition = null;
  }

  void _onTransitionEnded(
    _ShownReaction shown,
    AnimationController transition,
  ) {
    // Turning round mid-way ends the run it interrupted as well.
    if (!mounted ||
        !identical(shown.transition, transition) ||
        transition.isAnimating) {
      return;
    }
    setState(() {
      _settle(shown);
      if (shown.isLeaving) {
        _shown.remove(shown);
      }
    });
  }

  @override
  void dispose() {
    for (final shown in _shown) {
      shown.transition?.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_shown.isEmpty) {
      return const SizedBox.shrink();
    }
    final profiles = MemberProfilesScope.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        alignment: widget.alignment,
        children: [
          for (final shown in _shown)
            _ReactionChipTransition(
              key: ValueKey(shown.reaction.key),
              opacity: shown.opacity,
              scale: _scale.animate(shown.opacity),
              isLeaving: shown.isLeaving,
              child: _buildChip(context, shown.reaction, profiles),
            ),
        ],
      ),
    );
  }

  Widget _buildChip(
    BuildContext context,
    ChatMessageReaction reaction,
    RoomMemberProfileStore? profiles,
  ) {
    return _MessageReactionChip(
      reaction: reaction,
      sendersSummary: _reactionSendersSummary(context.l10n, reaction, profiles),
      chatFontScale: widget.chatFontScale,
      isPending: widget.isReactionPending(reaction.key),
      onReact: widget.onReact,
      onSummaryShown: () => _requestSummaryProfiles(reaction, profiles),
      onShowSenders: () => _showReactionSenders(
        context,
        roomId: widget.roomId,
        reactions: widget.watchReactions(),
        initialKey: reaction.key,
        onOpenProfile: widget.onOpenProfile,
      ),
    );
  }
}

/// Always around a chip, so that the chip keeps its state when it comes to
/// rest. A chip that leaves is no longer there to tap or to read out.
class _ReactionChipTransition extends StatelessWidget {
  final Animation<double> opacity;
  final Animation<double> scale;
  final bool isLeaving;
  final Widget child;

  const _ReactionChipTransition({
    super.key,
    required this.opacity,
    required this.scale,
    required this.isLeaving,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: isLeaving,
      child: ExcludeSemantics(
        excluding: isLeaving,
        child: FadeTransition(
          opacity: opacity,
          child: ScaleTransition(scale: scale, child: child),
        ),
      ),
    );
  }
}

/// A reaction and its count. Tapping toggles the own reaction; hovering
/// names who reacted, and a long press, right click or the context menu key
/// lists them.
class _MessageReactionChip extends StatelessWidget {
  static const double _maxReactionKeyWidth = 96;

  /// Matches the line height of a 14 pt emoji so mixed chips line up.
  static const double _imageReactionHeight = 18;

  final ChatMessageReaction reaction;
  final String sendersSummary;
  final double chatFontScale;
  final bool isPending;
  final void Function(String key, {String? shortcode}) onReact;
  final VoidCallback onShowSenders;

  /// Called when the summary is about to be shown, by hover or to a screen
  /// reader, to look up the names it shows.
  final VoidCallback onSummaryShown;

  const _MessageReactionChip({
    required this.reaction,
    required this.sendersSummary,
    required this.chatFontScale,
    required this.isPending,
    required this.onReact,
    required this.onShowSenders,
    required this.onSummaryShown,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final backgroundColor = reaction.isMe
        ? colorScheme.primaryContainer
        : colorScheme.surfaceContainerHighest;
    final foregroundColor = reaction.isMe
        ? colorScheme.onPrimaryContainer
        : colorScheme.onSurfaceVariant;
    final keyStyle = scaledChatTextStyle(
      const TextStyle(fontSize: 14),
      chatFontScale,
    );
    final label = reaction.label(l10n);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.contextMenu): onShowSenders,
        const SingleActivator(LogicalKeyboardKey.f10, shift: true):
            onShowSenders,
      },
      child: MouseRegion(
        onEnter: (_) => onSummaryShown(),
        child: Tooltip(
          richMessage: withEmojiFont(
            TextSpan(
              text: sendersSummary.isEmpty
                  ? label
                  : l10n.messageReactionSendersTooltip(sendersSummary, label),
            ),
            AppFonts.of(context).emoji,
          ),
          triggerMode: TooltipTriggerMode.manual,
          constraints: const BoxConstraints(maxWidth: 320),
          excludeFromSemantics: true,
          child: Semantics(
            label: l10n.messageReactionChipLabel(
              label,
              reaction.count,
              sendersSummary,
            ),
            button: true,
            selected: reaction.isMe,
            onLongPressHint: l10n.messageReactionShowSenders,
            onDidGainAccessibilityFocus: onSummaryShown,
            child: AnimatedOpacity(
              duration: Motion.of(context).short3,
              opacity: isPending ? 0.62 : 1,
              child: TweenAnimationBuilder<Color?>(
                tween: ColorTween(end: backgroundColor),
                duration: Motion.of(context).short3,
                curve: Motion.inPlace,
                builder: (context, color, child) => Material(
                  color: color,
                  borderRadius: BorderRadius.circular(999),
                  child: child,
                ),
                child: InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: isPending
                      ? null
                      : () => onReact(
                          reaction.key,
                          shortcode: reaction.shortcode,
                        ),
                  onLongPress: onShowSenders,
                  onSecondaryTap: onShowSenders,
                  child: ExcludeSemantics(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ConstrainedBox(
                            constraints: const BoxConstraints(
                              maxWidth: _maxReactionKeyWidth,
                            ),
                            child: reaction.isImage
                                ? _ImageReactionKey(
                                    reaction: reaction,
                                    height:
                                        _imageReactionHeight * chatFontScale,
                                    fallbackStyle: keyStyle,
                                  )
                                : EmojiText(
                                    reaction.key,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: keyStyle,
                                  ),
                          ),
                          if (reaction.count > 1) ...[
                            const SizedBox(width: 4),
                            Text(
                              reaction.count.toString(),
                              style: scaledChatTextStyleOrNull(
                                Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(
                                      color: foregroundColor,
                                      fontWeight: FontWeight.w700,
                                    ),
                                chatFontScale,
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
      ),
    );
  }
}

/// A custom image reaction (MSC4027), shown as its shortcode until the image
/// is available.
class _ImageReactionKey extends StatelessWidget {
  final ChatMessageReaction reaction;
  final double height;
  final TextStyle fallbackStyle;

  const _ImageReactionKey({
    required this.reaction,
    required this.height,
    required this.fallbackStyle,
  });

  @override
  Widget build(BuildContext context) {
    final label = reaction.label(context.l10n);
    return MxcImage(
      url: reaction.key,
      height: height,
      original: true,
      semanticLabel: label,
      fallback: reaction.shortcode == null
          ? null
          : Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: fallbackStyle,
            ),
    );
  }
}

/// [liveReactions] stands in for the timeline the list of who reacted
/// follows; it defaults to a fixed [reactions].
@visibleForTesting
Widget messageReactionChipsForTesting({
  required List<ChatMessageReaction> reactions,
  required void Function(String key, {String? shortcode}) onReact,
  ValueChanged<String>? onOpenProfile,
  List<RoomMember> members = const [],
  RoomMemberProfileStore? profiles,
  ValueListenable<List<ChatMessageReaction>?>? liveReactions,
}) {
  final store =
      profiles ??
      (RoomMemberProfileStore.detached('!room:localhost')..addMembers(members));
  return MemberProfilesScope(
    notifier: store,
    child: _MessageReactionChips(
      roomId: '!room:localhost',
      reactions: reactions,
      chatFontScale: 1,
      alignment: WrapAlignment.start,
      isReactionPending: (_) => false,
      onReact: onReact,
      onOpenProfile: onOpenProfile ?? (_) {},
      watchReactions: () =>
          liveReactions ?? ValueNotifier<List<ChatMessageReaction>?>(reactions),
    ),
  );
}

/// The hover summary of [reaction]; see [_reactionSendersSummary].
@visibleForTesting
String reactionSendersSummaryForTesting(
  AppLocalizations l10n,
  ChatMessageReaction reaction,
) => _reactionSendersSummary(l10n, reaction, null);

@visibleForTesting
Widget quickReactionMenuRowForTesting({required EmojiSkinTone skinTone}) =>
    _QuickReactionMenuRow(skinTone: skinTone, isReactionPending: (_) => false);
