import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/request_generation.dart';
import 'package:meteor/widgets/avatar.dart';

/// Lists a room's threads in the homeserver's order. Selecting a thread pops
/// the page with the thread root's event id.
class ThreadListPage extends StatefulWidget {
  final String roomId;
  final String roomName;

  const ThreadListPage({
    super.key,
    required this.roomId,
    required this.roomName,
  });

  @override
  State<ThreadListPage> createState() => _ThreadListPageState();
}

class _ThreadListPageState extends State<ThreadListPage> {
  static const double _loadMoreThreshold = 240;

  List<RoomThread> _threads = const [];
  bool _isLoading = true;
  bool _isReloading = false;
  bool _isLoadingMore = false;
  bool _endReached = false;
  HubException? _error;

  /// Reloading and loading more share one pagination cursor in Rust, so a
  /// reload makes any page still in flight stale.
  final RequestGeneration _requests = RequestGeneration();

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  Future<void> _reload() async {
    setState(() {
      _isLoading = _threads.isEmpty;
      _isReloading = true;
      _isLoadingMore = false;
      _error = null;
    });
    await _load(loadMore: false);
  }

  Future<void> _loadMore() async {
    if (_isLoading ||
        _isReloading ||
        _isLoadingMore ||
        _endReached ||
        _error != null) {
      return;
    }
    setState(() {
      _isLoadingMore = true;
    });
    await _load(loadMore: true);
  }

  Future<void> _load({required bool loadMore}) async {
    final request = _requests.begin();
    RoomThreadsPage? page;
    HubException? error;
    try {
      page = await Hub.roomThreads(widget.roomId, loadMore: loadMore);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted || !request.isCurrent) {
      return;
    }
    setState(() {
      _isLoading = false;
      _isReloading = false;
      _isLoadingMore = false;
      _error = error;
      if (page != null) {
        _threads = page.threads;
        _endReached = page.endReached;
      }
    });
  }

  bool _onScrollNotification(ScrollNotification notification) {
    final metrics = notification.metrics;
    if (metrics.extentAfter < _loadMoreThreshold) {
      unawaited(_loadMore());
    }
    return false;
  }

  void _openThread(RoomThread thread) {
    final rootEventId = thread.rootEventId;
    if (rootEventId != null) {
      Navigator.of(context).pop(rootEventId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(context.l10n.threadListTitle),
            Text(
              widget.roomName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: context.l10n.threadListRefresh,
            onPressed: _isLoading ? null : () => unawaited(_reload()),
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    final l10n = context.l10n;
    final error = _error;
    if (error != null && _threads.isEmpty) {
      return _ThreadsMessage(
        icon: Icons.error_outline,
        title: l10n.threadListLoadFailed,
        detail: describeHubError(l10n, error),
        action: FilledButton.tonal(
          onPressed: () => unawaited(_reload()),
          child: Text(l10n.retry),
        ),
      );
    }
    if (_threads.isEmpty) {
      return _ThreadsMessage(
        icon: Icons.forum_outlined,
        title: l10n.threadListEmptyTitle,
        detail: l10n.threadListEmptyDetail,
      );
    }

    final today = DateUtils.dateOnly(DateTime.now());
    return RefreshIndicator(
      onRefresh: _reload,
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScrollNotification,
        child: ListView.separated(
          padding: const EdgeInsets.symmetric(vertical: 8),
          itemCount: _threads.length + (_isLoadingMore ? 1 : 0),
          separatorBuilder: (context, index) =>
              const Divider(height: 1, indent: 72),
          itemBuilder: (context, index) {
            if (index == _threads.length) {
              return const Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final thread = _threads[index];
            return _ThreadListTile(
              roomId: widget.roomId,
              thread: thread,
              today: today,
              onTap: () => _openThread(thread),
            );
          },
        ),
      ),
    );
  }
}

class _ThreadListTile extends StatelessWidget {
  final String roomId;
  final RoomThread thread;
  final DateTime today;
  final VoidCallback onTap;

  const _ThreadListTile({
    required this.roomId,
    required this.thread,
    required this.today,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final root = thread.root;
    final latestReply = thread.summary.latestReply;

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Avatar(
              name: root.senderName,
              avatarUrl: root.senderAvatarUrl,
              roomId: roomId,
              radius: 20,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          root.senderName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        formatRoomListTimestamp(
                          thread.latestActivity,
                          today,
                          context.l10n,
                        ),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    root.preview.describeBy(context.l10n, root.senderName),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Icon(
                        Icons.forum_outlined,
                        size: 16,
                        color: colorScheme.primary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        thread.summary.replyCountLabel(context.l10n),
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: colorScheme.primary,
                        ),
                      ),
                      if (latestReply != null) ...[
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            latestReply.preview.isEmote
                                ? latestReply.preview.describeBy(
                                    context.l10n,
                                    latestReply.senderName,
                                  )
                                : context.l10n.chatRoomSenderPreview(
                                    latestReply.senderName,
                                    latestReply.preview.describe(context.l10n),
                                  ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ],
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

class _ThreadsMessage extends StatelessWidget {
  final IconData icon;
  final String title;
  final String detail;
  final Widget? action;

  const _ThreadsMessage({
    required this.icon,
    required this.title,
    required this.detail,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final action = this.action;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 16),
            Text(title, style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (action != null) ...[const SizedBox(height: 16), action],
          ],
        ),
      ),
    );
  }
}
