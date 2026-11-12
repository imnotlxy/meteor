import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/account_switcher.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/status_view.dart';

/// Opens [ShareTargetPage] as a full-screen page on compact layouts and as a
/// large dialog on wide ones. Completes with the room picked for the share,
/// or `null` once it was dropped or the page was closed for another reason,
/// such as an account switch.
Future<RoomSummary?> showShareTargetPage(
  BuildContext context, {
  IncomingShares? shares,
}) {
  final page = ShareTargetPage(shares: shares ?? IncomingShares.instance);
  if (MediaQuery.widthOf(context) < kTwoPaneBreakpoint) {
    return Navigator.of(context, rootNavigator: true).push<RoomSummary>(
      MaterialPageRoute(fullscreenDialog: true, builder: (_) => page),
    );
  }
  return showDialog<RoomSummary>(
    context: context,
    useRootNavigator: true,
    builder: (_) => Dialog(
      clipBehavior: Clip.antiAlias,
      insetPadding: const EdgeInsets.all(32),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 760),
        child: page,
      ),
    ),
  );
}

/// Picks the account and the chat for what another app shared.
///
/// Closing it, by its button or by going back, drops the share; the page
/// closed by anything else, e.g. while the account it switched to starts,
/// leaves the share waiting.
class ShareTargetPage extends StatefulWidget {
  const ShareTargetPage({required this.shares, super.key});

  final IncomingShares shares;

  @override
  State<ShareTargetPage> createState() => _ShareTargetPageState();
}

class _ShareTargetPageState extends State<ShareTargetPage> {
  final _scaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();
  final _searchController = SearchController();
  late final StreamSubscription<List<RoomSummary>> _roomListSubscription;
  List<RoomSummary>? _rooms;
  String _query = '';
  bool _isSwitchingAccount = false;

  @override
  void initState() {
    super.initState();
    _roomListSubscription = HubEvents.roomList.listen(_applyRooms);
    _searchController.addListener(_handleQueryChanged);
    _rooms = Hub.roomList();
    unawaited(AccountsStore.instance.refresh());
  }

  @override
  void dispose() {
    _roomListSubscription.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _applyRooms(List<RoomSummary> rooms) {
    if (mounted) setState(() => _rooms = rooms);
  }

  void _handleQueryChanged() {
    final query = _searchController.text.trim();
    if (query != _query) setState(() => _query = query);
  }

  void _discard() {
    unawaited(widget.shares.discard());
    Navigator.of(context).pop();
  }

  Future<void> _switchAccount(AccountSummary account) async {
    if (account.isActive || _isSwitchingAccount) return;
    setState(() => _isSwitchingAccount = true);
    try {
      // The share stays pending, and the next account's room list shows this
      // page again.
      await switchToAccount(account.id);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() => _isSwitchingAccount = false);
      final messenger = _scaffoldMessengerKey.currentState;
      if (messenger == null) return;
      showHubErrorSnackBarOn(
        messenger,
        context.l10n.accountsSwitchFailed,
        error,
        kind: ErrorVisibility.essential,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _discard();
      },
      child: ScaffoldMessenger(
        key: _scaffoldMessengerKey,
        child: Scaffold(
          appBar: AppBar(
            leading: CloseButton(onPressed: _discard),
            title: Text(l10n.shareTitle),
          ),
          body: ValueListenableBuilder(
            valueListenable: widget.shares.pending,
            builder: (context, content, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (content != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    child: SharePreviewCard(content: content),
                  ),
                // Picking a chat for it would do nothing.
                if (content == null || !content.isEmpty)
                  ..._buildChoices(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildChoices(BuildContext context) {
    final l10n = context.l10n;
    return [
      ValueListenableBuilder(
        valueListenable: AccountsStore.instance,
        builder: (context, accounts, _) => ShareAccountChoice(
          accounts: accounts,
          selectedId: accounts
              .where((account) => account.isActive)
              .firstOrNull
              ?.id,
          enabled: !_isSwitchingAccount,
          onSelected: _switchAccount,
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: SearchBar(
          controller: _searchController,
          hintText: l10n.shareSearchHint,
          leading: const Icon(Icons.search),
          elevation: const WidgetStatePropertyAll(0),
          trailing: [
            if (_query.isNotEmpty)
              IconButton(
                tooltip: l10n.clearSearch,
                icon: const Icon(Icons.close),
                onPressed: _searchController.clear,
              ),
          ],
        ),
      ),
      Expanded(child: LoadingTransition(child: _buildRoomList(context))),
    ];
  }

  Widget _buildRoomList(BuildContext context) {
    final allRooms = _rooms;
    if (allRooms == null || _isSwitchingAccount) {
      return const DelayedProgressIndicator();
    }
    final rooms = shareTargetRooms(allRooms, query: _query);
    if (rooms.isEmpty) {
      return StatusView(
        icon: _query.isEmpty ? Icons.forum_outlined : Icons.search_off,
        title: _query.isEmpty
            ? context.l10n.shareNoChats
            : context.l10n.shareNoMatchingChats,
      );
    }
    final colorScheme = Theme.of(context).colorScheme;
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 16),
      itemCount: rooms.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              _query.isEmpty
                  ? context.l10n.shareRecentChats
                  : context.l10n.shareSearchResults,
              style: Theme.of(context).textTheme.titleSmall
                  ?.copyWith(color: colorScheme.primary),
            ),
          );
        }
        final room = rooms[index - 1];
        return ShareTargetTile(
          room: room,
          onTap: () => Navigator.of(context).pop(room),
        );
      },
    );
  }
}

/// The chats [rooms] holds that a share can go to, the most recently active
/// first, narrowed to those matching [query] by name, alias or the partner of
/// a direct chat. Invites, spaces, rooms replaced by a newer version and
/// rooms the user may not write in are left out.
List<RoomSummary> shareTargetRooms(
  Iterable<RoomSummary> rooms, {
  String query = '',
}) {
  final needle = query.trim().toLowerCase();
  bool matches(RoomSummary room) =>
      needle.isEmpty ||
      room.name.toLowerCase().contains(needle) ||
      room.aliases.any((alias) => alias.toLowerCase().contains(needle)) ||
      (room.directUserId?.toLowerCase().contains(needle) ?? false);
  return rooms
      .where(
        (room) =>
            !room.isInvited &&
            !room.isSpace &&
            room.canSendMessages &&
            room.successor == null &&
            !room.isOutdatedVersion &&
            matches(room),
      )
      .toList()
    ..sort(_byRecentActivity);
}

int _byRecentActivity(RoomSummary left, RoomSummary right) {
  final leftTime = left.latestMessage?.timestamp;
  final rightTime = right.latestMessage?.timestamp;
  if (leftTime != null && rightTime != null && leftTime != rightTime) {
    return rightTime.compareTo(leftTime);
  }
  if (leftTime != null && rightTime == null) return -1;
  if (leftTime == null && rightTime != null) return 1;
  return left.name.toLowerCase().compareTo(right.name.toLowerCase());
}

/// What is about to be shared: the text, or how many files and which.
class SharePreviewCard extends StatelessWidget {
  const SharePreviewCard({required this.content, super.key});

  final SharedContent content;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final files = content.files;
    final text = content.text?.trim();
    final hasText = text != null && text.isNotEmpty;
    final icon = files.isEmpty
        ? Icons.notes
        : files.every((file) => file.mimeType?.startsWith('image/') ?? false)
        ? Icons.image_outlined
        : Icons.insert_drive_file_outlined;
    final iconWidget = Icon(icon, color: colorScheme.onSecondaryContainer);
    // Only the small copy the platform made is drawn, never the file: a
    // share extension has no memory to decode a photo with.
    final preview = files.firstOrNull?.previewPath;
    final details = [
      if (files.isNotEmpty) files.map((file) => file.name).join(', '),
      if (hasText && files.isNotEmpty) text,
      if (content.unreadableCount > 0)
        l10n.shareUnreadableFiles(content.unreadableCount),
    ];
    return Card.filled(
      margin: EdgeInsets.zero,
      color: colorScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: colorScheme.secondaryContainer,
                borderRadius: BorderRadius.circular(14),
              ),
              child: preview == null
                  ? iconWidget
                  : Image.file(
                      File(preview),
                      fit: BoxFit.cover,
                      cacheWidth: (44 * MediaQuery.devicePixelRatioOf(context))
                          .round(),
                      errorBuilder: (_, _, _) => iconWidget,
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    files.isNotEmpty
                        ? l10n.shareFileCount(files.length)
                        : hasText
                        ? text
                        : l10n.shareNothingToSend,
                    maxLines: files.isEmpty ? 3 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.titleSmall,
                  ),
                  for (final detail in details)
                    Text(
                      detail,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodyMedium?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The signed-in accounts to share from, shown when there is more than one.
class ShareAccountChoice extends StatelessWidget {
  const ShareAccountChoice({
    required this.accounts,
    required this.selectedId,
    required this.enabled,
    required this.onSelected,
    super.key,
  });

  final List<AccountSummary> accounts;
  final String? selectedId;
  final bool enabled;
  final ValueChanged<AccountSummary> onSelected;

  @override
  Widget build(BuildContext context) {
    final usable = accounts.where((account) => !account.needsSignIn);
    if (usable.length < 2) {
      return const SizedBox.shrink();
    }
    return SizedBox(
      height: 56,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        children: [
          for (final account in usable)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: ChoiceChip(
                avatar: AccountAvatar(account: account, radius: 12),
                label: Text(account.name),
                tooltip: account.userId,
                selected: account.id == selectedId,
                onSelected: enabled ? (_) => onSelected(account) : null,
              ),
            ),
        ],
      ),
    );
  }
}

/// One chat a share can go to. [showsPresence] is off where no account runs
/// to tell it; [isSelected] marks the chat picked where picking alone does
/// not send yet.
class ShareTargetTile extends StatelessWidget {
  const ShareTargetTile({
    required this.room,
    required this.onTap,
    this.showsPresence = true,
    this.isSelected = false,
    super.key,
  });

  final RoomSummary room;
  final VoidCallback onTap;
  final bool showsPresence;
  final bool isSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final subtitle = room.isDirect
        ? l10n.shareDirectChat
        : room.joinedMembersCount > 0
        ? l10n.shareMemberCount(room.joinedMembersCount)
        : null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: ListTile(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        selected: isSelected,
        selectedTileColor: colorScheme.secondaryContainer,
        selectedColor: colorScheme.onSecondaryContainer,
        leading: Avatar(
          name: room.name,
          avatarUrl: room.avatarUrl,
          roomId: room.id,
          presenceUserId: showsPresence ? room.directUserId : null,
          radius: 22,
        ),
        title: Text(room.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: subtitle == null ? null : Text(subtitle),
        trailing: isSelected ? const Icon(Icons.check_circle) : null,
        onTap: onTap,
      ),
    );
  }
}

/// Shown on the sign-in page while a share waits for an account to go to,
/// with a way to drop it instead.
class PendingShareNotice extends StatelessWidget {
  const PendingShareNotice({this.shares, super.key});

  final IncomingShares? shares;

  @override
  Widget build(BuildContext context) {
    final shares = this.shares ?? IncomingShares.instance;
    return ValueListenableBuilder(
      valueListenable: shares.pending,
      builder: (context, content, _) {
        if (content == null) {
          return const SizedBox.shrink();
        }
        final colorScheme = Theme.of(context).colorScheme;
        return Padding(
          padding: const EdgeInsets.only(bottom: 24),
          child: Card.filled(
            margin: EdgeInsets.zero,
            color: colorScheme.secondaryContainer,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.share_outlined,
                        color: colorScheme.onSecondaryContainer,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          context.l10n.shareSignInNotice,
                          style: TextStyle(
                            color: colorScheme.onSecondaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: TextButton(
                      onPressed: () => unawaited(shares.discard()),
                      child: Text(context.l10n.shareDiscard),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
