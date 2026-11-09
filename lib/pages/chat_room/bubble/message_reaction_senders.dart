part of 'message_bubble.dart';

/// The room's [RoomMemberProfileStore], so reactions can name who reacted;
/// rows showing a name rebuild once the store learns it.
class MemberProfilesScope extends InheritedNotifier<RoomMemberProfileStore> {
  const MemberProfilesScope({
    super.key,
    required RoomMemberProfileStore super.notifier,
    required super.child,
  });

  static RoomMemberProfileStore? of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<MemberProfilesScope>()
      ?.notifier;
}

/// Someone who reacted or voted, named as the room knows them, or by user
/// id until their profile is known.
class _ReactionSenderProfile {
  final String displayName;
  final String? avatarUrl;

  const _ReactionSenderProfile({required this.displayName, this.avatarUrl});

  factory _ReactionSenderProfile.resolve(
    String userId,
    RoomMemberProfileStore? profiles,
  ) {
    final profile = profiles?[userId];
    return _ReactionSenderProfile(
      displayName: profile?.displayName ?? userId,
      avatarUrl: profile?.avatarUrl,
    );
  }
}

/// A row of a [_ReactionSendersList].
typedef _ListedMember = ({String userId, bool isMe});

/// How many senders the hover summary of a reaction names.
const _summaryMaxNames = 10;

/// "You, Alice, Bob and 3 more": the senders in their own-first order, cut
/// after [_summaryMaxNames] so the hover popup of a busy reaction stays
/// small; the sheet lists everyone. Only the named senders are visited,
/// however many reacted.
String _reactionSendersSummary(
  AppLocalizations l10n,
  ChatMessageReaction reaction,
  RoomMemberProfileStore? profiles,
) {
  final senders = reaction.senders;
  const maxNames = _summaryMaxNames;
  final names = [
    for (final sender in senders.take(maxNames))
      sender.isMe
          ? l10n.memberBadgeYou
          : _ReactionSenderProfile.resolve(sender.userId, profiles).displayName,
  ].join(l10n.messageReactionNameSeparator);
  final hiddenCount = math.max(0, senders.length - maxNames);
  return hiddenCount > 0
      ? l10n.messageReactionNamesAndMore(names, hiddenCount)
      : names;
}

/// Looks up the names [_reactionSendersSummary] shows, and no others, so a
/// reaction of thousands costs at most a handful of lookups when looked at
/// and none otherwise.
void _requestSummaryProfiles(
  ChatMessageReaction reaction,
  RoomMemberProfileStore? profiles,
) {
  profiles?.request([
    for (final sender in reaction.senders.take(_summaryMaxNames))
      if (!sender.isMe) sender.userId,
  ]);
}

/// Part of one message, such as its reactions or poll, as its timeline
/// changes, read from the page's messages by event id each time; null once
/// the timeline no longer shows the message or it was deleted.
class LiveMessagePart<T> implements ValueListenable<T?> {
  final Listenable _timelineChanges;
  final List<ChatMessage> Function() _messages;
  final ChatMessage _message;
  final T? Function(ChatMessage message) _part;

  LiveMessagePart(
    this._timelineChanges,
    this._messages,
    this._message,
    this._part,
  );

  @override
  T? get value {
    final eventId = _message.eventId;
    for (final message in _messages()) {
      if (eventId == null
          ? message.id == _message.id
          : message.eventId == eventId) {
        return message.isDeleted ? null : _part(message);
      }
    }
    return null;
  }

  @override
  void addListener(VoidCallback listener) =>
      _timelineChanges.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      _timelineChanges.removeListener(listener);
}

/// Lists who reacted to a message, one tab per reaction key, starting at
/// [initialKey]: a dialog on wide layouts and a bottom sheet on compact ones.
/// It follows [reactions] and [profiles] while open and closes once the
/// message has no reactions left.
Future<void> _showReactionSenders(
  BuildContext context, {
  required String roomId,
  required ValueListenable<List<ChatMessageReaction>?> reactions,
  required String initialKey,
  required ValueChanged<String> onOpenProfile,
}) async {
  if (reactions.value?.isEmpty ?? true) {
    return;
  }
  final profiles = MemberProfilesScope.of(context);
  final customEmoji = AppSettingsScope.maybeRead(context)?.customEmoji;
  Widget view({required bool showsCloseButton}) => _ReactionSendersView(
    roomId: roomId,
    reactions: reactions,
    initialKey: initialKey,
    profiles: profiles,
    customEmoji: customEmoji,
    showsCloseButton: showsCloseButton,
    onOpenProfile: onOpenProfile,
  );
  return _showMemberListModal(context, view);
}

/// Shows a list of room members as a dialog on wide layouts and a bottom
/// sheet on compact ones; dialogs need a close button, sheets close by
/// dragging or tapping outside.
Future<void> _showMemberListModal(
  BuildContext context,
  Widget Function({required bool showsCloseButton}) view,
) {
  if (MediaQuery.widthOf(context) < kTwoPaneBreakpoint) {
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.heightOf(sheetContext) * 0.7,
        ),
        child: view(showsCloseButton: false),
      ),
    );
  }
  return showDialog<void>(
    context: context,
    builder: (_) => Dialog(
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 560),
        child: view(showsCloseButton: true),
      ),
    ),
  );
}

class _ReactionSendersView extends StatefulWidget {
  final String roomId;
  final ValueListenable<List<ChatMessageReaction>?> reactions;
  final String initialKey;
  final RoomMemberProfileStore? profiles;
  final CustomEmojiController? customEmoji;

  /// Dialogs need one; sheets close by dragging or tapping outside.
  final bool showsCloseButton;
  final ValueChanged<String> onOpenProfile;

  const _ReactionSendersView({
    required this.roomId,
    required this.reactions,
    required this.initialKey,
    required this.profiles,
    required this.customEmoji,
    required this.showsCloseButton,
    required this.onOpenProfile,
  });

  @override
  State<_ReactionSendersView> createState() => _ReactionSendersViewState();
}

class _ReactionSendersViewState extends State<_ReactionSendersView>
    with TickerProviderStateMixin {
  /// A [ListTile] with a subtitle.
  static const double _tileHeight = 72;

  /// Opened only with reactions, so never empty until [_close].
  late List<ChatMessageReaction> _reactions =
      widget.reactions.value ?? const [];

  late TabController _tabs = _tabController(
    _reactions.indexWhere((reaction) => reaction.key == widget.initialKey),
  );

  bool _isClosing = false;

  @override
  void initState() {
    super.initState();
    widget.reactions.addListener(_onReactionsChanged);
    widget.profiles?.addListener(_onProfilesChanged);
  }

  @override
  void dispose() {
    widget.reactions.removeListener(_onReactionsChanged);
    widget.profiles?.removeListener(_onProfilesChanged);
    _tabs.dispose();
    super.dispose();
  }

  TabController _tabController(int index) => TabController(
    length: _reactions.length,
    initialIndex: index.clamp(0, _reactions.length - 1),
    vsync: this,
  );

  void _onProfilesChanged() {
    if (!_isClosing) {
      setState(() {});
    }
  }

  /// Stays on the shown reaction wherever it moved; when it is gone, on the
  /// one that took its place.
  void _onReactionsChanged() {
    if (_isClosing) {
      return;
    }
    final reactions = widget.reactions.value;
    if (reactions == null || reactions.isEmpty) {
      _close();
      return;
    }
    final shownKey = _reactions[_tabs.index].key;
    final keysChanged =
        reactions.length != _reactions.length ||
        Iterable.generate(reactions.length)
            .any((index) => reactions[index].key != _reactions[index].key);
    setState(() {
      _reactions = reactions;
      if (keysChanged) {
        final shownIndex = reactions.indexWhere(
          (reaction) => reaction.key == shownKey,
        );
        final replaced = _tabs;
        _tabs = _tabController(shownIndex < 0 ? replaced.index : shownIndex);
        // The tab bar lets go of the old controller in this rebuild.
        WidgetsBinding.instance.addPostFrameCallback((_) => replaced.dispose());
      }
    });
  }

  void _close() {
    _isClosing = true;
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) {
      return;
    }
    final navigator = Navigator.of(context);
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  void _openProfile(String userId) {
    Navigator.of(context).pop();
    widget.onOpenProfile(userId);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsetsDirectional.fromSTEB(
            24,
            widget.showsCloseButton ? 16 : 0,
            12,
            4,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  l10n.messageReactions,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              if (widget.customEmoji case final customEmoji?)
                ListenableBuilder(
                  listenable: _tabs,
                  builder: (context, _) => _AddReactionToMyEmojiButton(
                    reactionKey: _reactions[_tabs.index].key,
                    customEmoji: customEmoji,
                  ),
                ),
              if (widget.showsCloseButton)
                IconButton(
                  tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
            ],
          ),
        ),
        TabBar(
          controller: _tabs,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          dividerColor: colorScheme.outlineVariant,
          tabs: [
            for (final reaction in _reactions)
              _ReactionSendersTab(reaction: reaction),
          ],
        ),
        Flexible(
          child: SizedBox(
            height: _listHeight(context),
            child: TabBarView(
              controller: _tabs,
              children: [
                for (final reaction in _reactions)
                  _ReactionSendersList(
                    key: ValueKey(reaction.key),
                    roomId: widget.roomId,
                    members: [
                      for (final sender in reaction.senders)
                        (userId: sender.userId, isMe: sender.isMe),
                    ],
                    profiles: widget.profiles,
                    onOpenProfile: _openProfile,
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Tall enough for the longest list, so a sheet of a few reactions doesn't
  /// open mostly empty; the surrounding sheet or dialog caps it.
  double _listHeight(BuildContext context) {
    final longest = _reactions
        .map((reaction) => reaction.senders.length)
        .reduce(math.max);
    return MediaQuery.textScalerOf(context).scale(_tileHeight) * longest +
        _ReactionSendersList.verticalPadding * 2;
  }
}

class _ReactionSendersTab extends StatelessWidget {
  static const double _keyHeight = 20;

  final ChatMessageReaction reaction;

  const _ReactionSendersTab({required this.reaction});

  @override
  Widget build(BuildContext context) {
    final label = reaction.label(context.l10n);
    return Semantics(
      label: context.l10n.messageReactionTab(label, reaction.senders.length),
      excludeSemantics: true,
      child: Tab(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 96),
              child: reaction.isImage
                  ? MxcImage(
                      url: reaction.key,
                      height: _keyHeight,
                      original: true,
                      semanticLabel: label,
                      fallback: Text(label, maxLines: 1),
                    )
                  : EmojiText(
                      reaction.key,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16),
                    ),
            ),
            Text(reaction.senders.length.toString()),
          ],
        ),
      ),
    );
  }
}

/// Everyone who sent one reaction or chose one poll answer; only the rows
/// built, i.e. shown or about to be, look up their member's profile.
class _ReactionSendersList extends StatelessWidget {
  static const double verticalPadding = 8;

  final String roomId;
  final List<_ListedMember> members;
  final RoomMemberProfileStore? profiles;
  final ValueChanged<String> onOpenProfile;

  const _ReactionSendersList({
    super.key,
    required this.roomId,
    required this.members,
    required this.profiles,
    required this.onOpenProfile,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListView.builder(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: verticalPadding),
      itemCount: members.length,
      itemBuilder: (context, index) {
        final member = members[index];
        final userId = member.userId;
        profiles?.requestShown(userId);
        final profile = _ReactionSenderProfile.resolve(userId, profiles);
        return ListTile(
          leading: Avatar(
            name: profile.displayName,
            avatarUrl: profile.avatarUrl,
            roomId: roomId,
            radius: 18,
          ),
          title: EmojiText(
            profile.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: profile.displayName == userId
              ? null
              : Text(userId, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: member.isMe
              ? Text(
                  context.l10n.memberBadgeYou,
                  style: Theme.of(context).textTheme.labelMedium
                      ?.copyWith(color: colorScheme.primary),
                )
              : null,
          onTap: () => onOpenProfile(userId),
        );
      },
    );
  }
}

/// Keeps the emoji of the shown reaction in "My emoji", e.g. to react with a
/// flag later; custom image reactions have no emoji to keep.
class _AddReactionToMyEmojiButton extends StatelessWidget {
  final String reactionKey;
  final CustomEmojiController customEmoji;

  const _AddReactionToMyEmojiButton({
    required this.reactionKey,
    required this.customEmoji,
  });

  @override
  Widget build(BuildContext context) {
    final emoji = EmojiCatalog.qualify(reactionKey);
    if (emoji == null) {
      return const SizedBox.shrink();
    }
    final l10n = context.l10n;
    return ValueListenableBuilder(
      valueListenable: customEmoji,
      builder: (context, _, _) {
        final isAdded = customEmoji.contains(emoji);
        return IconButton(
          tooltip: isAdded
              ? l10n.customEmojiAlreadyMine
              : customEmoji.isFull
              ? l10n.customEmojiFull(CustomEmojiController.maxCount)
              : l10n.customEmojiAddToMine,
          isSelected: isAdded,
          icon: const Icon(Icons.star_outline),
          selectedIcon: const Icon(Icons.star),
          onPressed: isAdded || customEmoji.isFull
              ? null
              : () => customEmoji.add([CustomEmoji(emoji)]),
        );
      },
    );
  }
}
