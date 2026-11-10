import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/share_send.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/pages/share_target_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/share_extension/share_host.dart';
import 'package:meteor/widgets/status_view.dart';

/// The share extension's whole interface: picks the account and the chat for
/// [content], takes a caption, sends, shows how far the sending is and closes
/// once it is through. A failure stays on the sheet with the choice to try
/// again, which sends only what is still missing.
class ShareSheet extends StatefulWidget {
  const ShareSheet({
    required this.hub,
    required this.host,
    required this.content,
    this.onAccountSelected,
    super.key,
  });

  final ShareHub hub;
  final ShareHost host;
  final SharedContent content;

  /// Told the account whose chats are shown, before they are asked for.
  final ValueChanged<String>? onAccountSelected;

  @override
  State<ShareSheet> createState() => _ShareSheetState();
}

enum _Stage { picking, sending, cancelling, cancelled, failed }

class _ShareSheetState extends State<ShareSheet> {
  late final _textController = TextEditingController(
    text: widget.content.text?.trim(),
  );
  final _searchController = TextEditingController();
  late final StreamSubscription<ShareProgress> _progressSubscription;

  List<AccountSummary>? _accounts;
  HubException? _accountsFailure;
  String? _accountId;

  /// The chats to choose from, `null` until some list of them is there.
  List<RoomSummary>? _rooms;
  HubException? _roomsFailure;
  RoomSummary? _target;
  _Stage _stage = _Stage.picking;
  ShareProgress? _progress;
  HubErrorCode? _sendFailure;

  SharedContent get _content => widget.content;

  String? get _text {
    final text = _textController.text.trim();
    return text.isEmpty ? null : text;
  }

  /// What the share is sent as, in the order of `messages_of` in
  /// `native/meteor-matrix/src/share/send.rs`, which [ShareProgress.sent]
  /// counts in.
  List<String> get _messageLabels {
    final files = _content.files;
    if (files.length == 1) return [files.single.name];
    return [?_text, for (final file in files) file.name];
  }

  int get _sentCount => _progress?.sent ?? 0;

  bool get _canSend =>
      _target != null && (_content.files.isNotEmpty || _text != null);

  @override
  void initState() {
    super.initState();
    _progressSubscription = HubEvents.shareProgress
        .where((progress) => progress.shareId == _content.id)
        .listen((progress) => setState(() => _progress = progress));
    _textController.addListener(_rebuild);
    _searchController.addListener(_rebuild);
    unawaited(_loadAccounts());
  }

  @override
  void dispose() {
    unawaited(_progressSubscription.cancel());
    _textController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _rebuild() => setState(() {});

  Future<void> _loadAccounts() async {
    setState(() => _accountsFailure = null);
    try {
      final accounts = await widget.hub.accounts();
      if (!mounted) return;
      final usable = accounts.where((account) => !account.needsSignIn);
      final first =
          usable.where((account) => account.isActive).firstOrNull ??
          usable.firstOrNull;
      setState(() => _accounts = accounts);
      if (first != null) {
        unawaited(_selectAccount(first));
      }
    } on HubException catch (error) {
      if (mounted) setState(() => _accountsFailure = error);
    }
  }

  /// Shows the chats stored of [account] at once, if any are, and then
  /// those the server has now. Without the server a stored list stays as it
  /// is, with nothing said of it.
  Future<void> _selectAccount(AccountSummary account) async {
    widget.onAccountSelected?.call(account.id);
    setState(() {
      _accountId = account.id;
      _rooms = null;
      _roomsFailure = null;
      _target = null;
    });
    bool isCurrent() => mounted && _accountId == account.id;
    try {
      final stored = await widget.hub.rooms(account.id);
      if (!isCurrent()) return;
      if (stored.isStored) setState(() => _rooms = stored.rooms);
      final fresh = await widget.hub.refreshRooms(account.id);
      if (!isCurrent()) return;
      setState(() {
        _rooms = fresh.rooms;
        if (_stage == _Stage.picking) {
          _target = fresh.rooms
              .where((room) => room.id == _target?.id)
              .firstOrNull;
        }
      });
    } on HubException catch (error) {
      if (isCurrent() && _rooms == null) {
        setState(() => _roomsFailure = error);
      }
    }
  }

  Future<void> _send() async {
    final target = _target;
    final accountId = _accountId;
    if (target == null || accountId == null) return;
    setState(() {
      _stage = _Stage.sending;
      _sendFailure = null;
    });
    try {
      await widget.hub.send(
        shareId: _content.id,
        account: accountId,
        roomId: target.id,
        text: _text,
        files: _content.files,
      );
    } on HubException catch (error) {
      if (error.code == HubErrorCode.cancelled) {
        // What went out before the cancelling stays in the chat, so the
        // sheet stays to say which it was.
        if (_sentCount == 0 || !mounted) return _close(sent: false);
        setState(() => _stage = _Stage.cancelled);
      } else if (mounted) {
        setState(() {
          _stage = _Stage.failed;
          _sendFailure = error.code;
        });
      }
      return;
    }
    await _close(sent: true);
  }

  Future<void> _cancelSending() async {
    setState(() => _stage = _Stage.cancelling);
    // The send ends as cancelled.
    await widget.hub.cancel(_content.id);
  }

  Future<void> _close({required bool sent}) async {
    try {
      await widget.hub.close();
    } on HubException {
      // Nothing is left to do about accounts that would not let go: the
      // process ends with the sheet.
    }
    await (sent ? widget.host.done() : widget.host.cancel());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final isPicking = _stage == _Stage.picking;
    return PopScope(
      canPop: false,
      child: Scaffold(
        appBar: AppBar(
          leading: isPicking
              ? CloseButton(onPressed: () => _close(sent: false))
              : null,
          automaticallyImplyLeading: false,
          title: Text(l10n.shareTitle),
          actions: [
            if (isPicking && _accountId != null && !_content.isEmpty)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 12),
                child: FilledButton(
                  onPressed: _canSend ? _send : null,
                  child: Text(l10n.chatRoomSend),
                ),
              ),
          ],
        ),
        body: SafeArea(top: false, child: _buildBody(context)),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final l10n = context.l10n;
    switch (_stage) {
      case _Stage.sending || _Stage.cancelling:
        return _SendingView(
          target: _target!,
          progress: _progress,
          onCancel: _stage == _Stage.sending ? _cancelSending : null,
        );
      case _Stage.cancelled:
        return _StoppedView(
          icon: Icons.cancel_outlined,
          title: l10n.shareCancelledTitle,
          labels: _messageLabels,
          sentCount: _sentCount,
          actions: [
            FilledButton(
              onPressed: () => _close(sent: false),
              child: Text(l10n.close),
            ),
          ],
        );
      case _Stage.failed:
        final failure = _sendFailure!;
        final needsSignIn = failure == HubErrorCode.needsSignIn;
        return _StoppedView(
          icon: Icons.error_outline_rounded,
          title: l10n.shareSendFailed,
          message: needsSignIn
              ? l10n.shareNeedsSignIn
              : describeHubErrorCode(l10n, failure),
          labels: _messageLabels,
          sentCount: _sentCount,
          actions: [
            OutlinedButton(
              onPressed: () => _close(sent: false),
              child: Text(l10n.cancel),
            ),
            if (!needsSignIn)
              FilledButton(onPressed: _send, child: Text(l10n.retry)),
          ],
        );
      case _Stage.picking:
    }
    final accountsFailure = _accountsFailure;
    if (accountsFailure != null) {
      return StatusView.error(
        message: describeHubError(l10n, accountsFailure),
        onRetry: _loadAccounts,
      );
    }
    final accounts = _accounts;
    if (accounts == null) {
      return const ShareWaiting();
    }
    if (_accountId == null) {
      return StatusView(
        icon: Icons.login,
        title: l10n.shareNeedsSignInTitle,
        message: l10n.shareNeedsSignIn,
        action: FilledButton(
          onPressed: () => _close(sent: false),
          child: Text(l10n.close),
        ),
      );
    }
    final files = _content.files;
    final hasPreview = files.isNotEmpty || _content.unreadableCount > 0;
    return CustomScrollView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        if (hasPreview)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: SharePreviewCard(
                content: SharedContent(
                  id: _content.id,
                  files: files,
                  unreadableCount: _content.unreadableCount,
                ),
              ),
            ),
          ),
        if (!_content.isEmpty) ..._buildChoices(context, accounts),
      ],
    );
  }

  List<Widget> _buildChoices(
    BuildContext context,
    List<AccountSummary> accounts,
  ) {
    final l10n = context.l10n;
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: TextField(
            controller: _textController,
            minLines: 1,
            maxLines: 4,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(
              hintText: _content.files.isEmpty
                  ? l10n.shareMessageHint
                  : l10n.attachmentCaptionHint,
            ),
          ),
        ),
      ),
      SliverToBoxAdapter(
        child: ShareAccountChoice(
          accounts: accounts,
          selectedId: _accountId,
          enabled: true,
          onSelected: _selectAccount,
        ),
      ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: SearchBar(
            controller: _searchController,
            hintText: l10n.shareSearchHint,
            leading: const Icon(Icons.search),
            elevation: const WidgetStatePropertyAll(0),
            trailing: [
              if (_searchController.text.isNotEmpty)
                IconButton(
                  tooltip: l10n.clearSearch,
                  icon: const Icon(Icons.close),
                  onPressed: _searchController.clear,
                ),
            ],
          ),
        ),
      ),
      ..._buildRooms(context),
    ];
  }

  List<Widget> _buildRooms(BuildContext context) {
    final l10n = context.l10n;
    Widget filling(Widget child) =>
        SliverFillRemaining(hasScrollBody: false, child: child);
    final failure = _roomsFailure;
    if (failure != null) {
      final needsSignIn = failure.code == HubErrorCode.needsSignIn;
      return [
        filling(
          StatusView.error(
            message: needsSignIn
                ? l10n.shareNeedsSignIn
                : l10n.shareChatsUnavailable,
            onRetry: needsSignIn
                ? null
                : () => _selectAccount(
                    _accounts!.firstWhere(
                      (account) => account.id == _accountId,
                    ),
                  ),
          ),
        ),
      ];
    }
    final loaded = _rooms;
    if (loaded == null) {
      return [filling(ShareWaiting(message: l10n.shareLoadingChats))];
    }
    final query = _searchController.text;
    final rooms = shareTargetRooms(loaded, query: query);
    if (rooms.isEmpty) {
      return [
        filling(
          StatusView(
            icon: query.isEmpty ? Icons.forum_outlined : Icons.search_off,
            title: query.isEmpty
                ? l10n.shareNoChats
                : l10n.shareNoMatchingChats,
          ),
        ),
      ];
    }
    final theme = Theme.of(context);
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text(
            query.isEmpty ? l10n.shareRecentChats : l10n.shareSearchResults,
            style: theme.textTheme.titleSmall?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.only(bottom: 16),
        sliver: SliverList.builder(
          itemCount: rooms.length,
          itemBuilder: (context, index) {
            final room = rooms[index];
            return ShareTargetTile(
              room: room,
              showsPresence: false,
              isSelected: room.id == _target?.id,
              onTap: () => setState(
                () => _target = room.id == _target?.id ? null : room,
              ),
            );
          },
        ),
      ),
    ];
  }
}

/// What the sheet shows while it reads what it needs to open. Nothing in it
/// moves: on macOS the engine answers every frame at once until the display
/// link of a window just put on screen first ticks, and makes a new surface
/// for each, so that a spinner there costs tens of megabytes.
class ShareWaiting extends StatelessWidget {
  const ShareWaiting({this.message, super.key});

  /// What is being waited for, if it is not the sheet itself.
  final String? message;

  @override
  Widget build(BuildContext context) => Center(
    child: Text(
      message ?? context.l10n.sharePreparing,
      style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
    ),
  );
}

/// How far the sending to [target] is, with the way out of it.
class _SendingView extends StatelessWidget {
  const _SendingView({
    required this.target,
    required this.progress,
    required this.onCancel,
  });

  final RoomSummary target;
  final ShareProgress? progress;

  /// `null` once the sending is being cancelled.
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final progress = this.progress;
    final isCancelling = onCancel == null;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              isCancelling
                  ? l10n.shareCancelling
                  : l10n.shareSendingTo(target.name),
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 20),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: LinearProgressIndicator(
                value: isCancelling ? null : progress?.fraction,
                borderRadius: BorderRadius.circular(4),
                minHeight: 6,
              ),
            ),
            const SizedBox(height: 12),
            if (!isCancelling && progress != null && progress.messages > 1)
              Text(
                l10n.shareSendingCount(
                  (progress.sent + 1).clamp(1, progress.messages),
                  progress.messages,
                ),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            const SizedBox(height: 20),
            OutlinedButton(onPressed: onCancel, child: Text(l10n.cancel)),
          ],
        ),
      ),
    );
  }
}

/// Why the sending ended before all was sent, and which of it went out
/// before that and stays in the chat.
class _StoppedView extends StatelessWidget {
  const _StoppedView({
    required this.icon,
    required this.title,
    this.message,
    required this.labels,
    required this.sentCount,
    required this.actions,
  });

  final IconData icon;
  final String title;
  final String? message;

  /// The messages of the share in the order they are sent in.
  final List<String> labels;
  final int sentCount;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final message = this.message;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 48, color: colorScheme.onSurfaceVariant),
              const SizedBox(height: 16),
              Text(
                title,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium,
              ),
              if (message != null) ...[
                const SizedBox(height: 8),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              if (sentCount > 0) ...[
                const SizedBox(height: 16),
                Text(
                  l10n.shareSentSoFar(sentCount, labels.length),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 8),
                for (final (index, label) in labels.indexed)
                  _MessageOutcome(label: label, isSent: index < sentCount),
              ],
              const SizedBox(height: 20),
              Wrap(spacing: 12, children: actions),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageOutcome extends StatelessWidget {
  const _MessageOutcome({required this.label, required this.isSent});

  final String label;
  final bool isSent;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(
            isSent ? Icons.check_circle : Icons.radio_button_unchecked,
            size: 20,
            color: isSent ? colorScheme.primary : colorScheme.outline,
            semanticLabel: isSent ? l10n.shareItemSent : l10n.shareItemNotSent,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: isSent
                    ? colorScheme.onSurface
                    : colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
