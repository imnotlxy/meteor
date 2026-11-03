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
  final List<ChatMessageReaction> reactions;
  final double chatFontScale;
  final WrapAlignment alignment;
  final bool Function(String emoji) isReactionPending;
  final void Function(String key, {String? shortcode}) onReact;

  const _MessageReactionChips({
    required this.reactions,
    required this.chatFontScale,
    required this.alignment,
    required this.isReactionPending,
    required this.onReact,
  });

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      alignment: alignment,
      children: [
        for (final reaction in reactions)
          _MessageReactionChip(
            reaction: reaction,
            chatFontScale: chatFontScale,
            isPending: isReactionPending(reaction.key),
            onReact: onReact,
          ),
      ],
    );
  }
}

/// A reaction and its count; emoji reactions can be kept in "My emoji"
/// from a long press or right click, e.g. to react with a flag later.
class _MessageReactionChip extends StatelessWidget {
  static const double _maxReactionKeyWidth = 96;

  /// Matches the line height of a 14 pt emoji so mixed chips line up.
  static const double _imageReactionHeight = 18;

  final ChatMessageReaction reaction;
  final double chatFontScale;
  final bool isPending;
  final void Function(String key, {String? shortcode}) onReact;

  const _MessageReactionChip({
    required this.reaction,
    required this.chatFontScale,
    required this.isPending,
    required this.onReact,
  });

  @override
  Widget build(BuildContext context) {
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
    final emoji = reaction.isImage ? null : EmojiCatalog.qualify(reaction.key);
    final customEmoji = emoji == null
        ? null
        : AppSettingsScope.maybeRead(context)?.customEmoji;

    return AnimatedOpacity(
      duration: const Duration(milliseconds: 140),
      opacity: isPending ? 0.62 : 1,
      child: Material(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: isPending
              ? null
              : () => onReact(reaction.key, shortcode: reaction.shortcode),
          onLongPress: customEmoji == null
              ? null
              : () => _showMenu(context, customEmoji, null),
          onSecondaryTapUp: customEmoji == null
              ? null
              : (details) =>
                    _showMenu(context, customEmoji, details.globalPosition),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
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
                          height: _imageReactionHeight * chatFontScale,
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
                      Theme.of(context).textTheme.labelSmall?.copyWith(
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
    );
  }

  Future<void> _showMenu(
    BuildContext context,
    CustomEmojiController customEmoji,
    Offset? pointer,
  ) async {
    final l10n = context.l10n;
    final emoji = EmojiCatalog.qualify(reaction.key)!;
    final box = context.findRenderObject()! as RenderBox;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final anchor = pointer != null
        ? pointer & Size.zero
        : box.localToGlobal(Offset.zero) & box.size;
    final isAdded = customEmoji.contains(emoji);
    final add = await showPopDialogMenu<bool>(
      context: context,
      position: RelativeRect.fromRect(anchor, Offset.zero & overlay.size),
      items: [
        PopDialogMenuItem(
          value: true,
          icon: isAdded ? Icons.star : Icons.star_outline,
          label: isAdded
              ? l10n.customEmojiAlreadyMine
              : customEmoji.isFull
              ? l10n.customEmojiFull(CustomEmojiController.maxCount)
              : l10n.customEmojiAddToMine,
          enabled: !isAdded && !customEmoji.isFull,
        ),
      ],
    );
    if (add ?? false) {
      customEmoji.add([CustomEmoji(emoji)]);
    }
  }
}

/// A custom image reaction (MSC4027), named by its shortcode in the tooltip
/// and shown as that text until the image is available.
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
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: MxcImage(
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
      ),
    );
  }
}

@visibleForTesting
Widget messageReactionChipsForTesting({
  required List<ChatMessageReaction> reactions,
  required void Function(String key, {String? shortcode}) onReact,
}) {
  return _MessageReactionChips(
    reactions: reactions,
    chatFontScale: 1,
    alignment: WrapAlignment.start,
    isReactionPending: (_) => false,
    onReact: onReact,
  );
}

@visibleForTesting
Widget quickReactionMenuRowForTesting({required EmojiSkinTone skinTone}) =>
    _QuickReactionMenuRow(skinTone: skinTone, isReactionPending: (_) => false);
