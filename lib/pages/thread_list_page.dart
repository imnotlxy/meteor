import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/thread_list_model.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/widgets/relative_timestamp.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/services/account_scope.dart';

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

class _ThreadListPageState extends State<ThreadListPage> with AccountScoped {
  static const double _loadMoreThreshold = 240;

  late final ThreadListModel _model;

  @override
  void initState() {
    super.initState();
    _model = ThreadListModel(hub, widget.roomId)
      ..addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  bool _onScrollNotification(ScrollNotification notification) {
    final metrics = notification.metrics;
    if (metrics.extentAfter < _loadMoreThreshold) {
      unawaited(_model.loadMore());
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
            onPressed: _model.isLoading
                ? null
                : () => unawaited(_model.reload()),
          ),
        ],
      ),
      body: LoadingTransition(child: _buildBody()),
    );
  }

  Widget _buildBody() {
    if (_model.isLoading) {
      return const DelayedProgressIndicator();
    }
    final l10n = context.l10n;
    final threads = _model.threads;
    final error = _model.error;
    if (error != null && threads.isEmpty) {
      return StatusView.error(
        title: l10n.threadListLoadFailed,
        message: describeHubError(l10n, error),
        onRetry: () => unawaited(_model.reload()),
      );
    }
    if (threads.isEmpty) {
      return StatusView(
        icon: Icons.forum_outlined,
        title: l10n.threadListEmptyTitle,
        message: l10n.threadListEmptyDetail,
      );
    }

    final today = DateUtils.dateOnly(DateTime.now());
    return RefreshIndicator(
      onRefresh: _model.reload,
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScrollNotification,
        child: ContentWidthPadding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          builder: (context, padding) => ListView.separated(
            padding: padding,
            itemCount: threads.length + (_model.isLoadingMore ? 1 : 0),
            separatorBuilder: (context, index) =>
                const Divider(height: 1, indent: 72),
            itemBuilder: (context, index) {
              if (index == threads.length) {
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              final thread = threads[index];
              return _ThreadListTile(
                roomId: widget.roomId,
                thread: thread,
                today: today,
                onTap: () => _openThread(thread),
              );
            },
          ),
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
                        formatRelativeTimestamp(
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
