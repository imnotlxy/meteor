part of 'chat_room_page.dart';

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
                child: _ReactionEmoticonPicker(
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

class _MessageReactionChips extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final profiles = _MemberProfilesScope.of(context);
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      alignment: alignment,
      children: [
        for (final reaction in reactions)
          _MessageReactionChip(
            reaction: reaction,
            sendersSummary: _reactionSendersSummary(
              context.l10n,
              reaction,
              profiles,
            ),
            chatFontScale: chatFontScale,
            isPending: isReactionPending(reaction.key),
            onReact: onReact,
            onSummaryShown: () => _requestSummaryProfiles(reaction, profiles),
            onShowSenders: () => _showReactionSenders(
              context,
              roomId: roomId,
              reactions: watchReactions(),
              initialKey: reaction.key,
              onOpenProfile: onOpenProfile,
            ),
          ),
      ],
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
    final keyStyle = _scaledChatTextStyle(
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
              duration: const Duration(milliseconds: 140),
              opacity: isPending ? 0.62 : 1,
              child: Material(
                color: backgroundColor,
                borderRadius: BorderRadius.circular(999),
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
                              style: _scaledChatTextStyleOrNull(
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
  return _MemberProfilesScope(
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
