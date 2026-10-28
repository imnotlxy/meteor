import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/native/hub.dart';

/// Room list header title that doubles as a sync indicator, Telegram-style:
/// shows "Chats" when the sync loop is idle, otherwise a small spinner with
/// "Connecting…" or "Updating…". After a failed sync the cause is shown below
/// and tapping the title opens the full error with a "Retry now" action.
class SyncStatusTitle extends StatefulWidget {
  const SyncStatusTitle({this.style, super.key});

  final TextStyle? style;

  @override
  State<SyncStatusTitle> createState() => _SyncStatusTitleState();
}

class _SyncStatusTitleState extends State<SyncStatusTitle> {
  late final StreamSubscription<SyncStatus> _subscription;
  SyncStatus _status = SyncStatus.initial;

  @override
  void initState() {
    super.initState();
    _subscription = HubEvents.syncState.listen(_setStatus);
    unawaited(_loadInitialStatus());
  }

  Future<void> _loadInitialStatus() async {
    try {
      _setStatus(await Hub.syncState());
    } on HubException {
      // The pushed `sync_state` stream will catch up.
    }
  }

  void _setStatus(SyncStatus status) {
    if (!mounted || _status == status) {
      return;
    }
    setState(() {
      _status = status;
    });
  }

  @override
  void dispose() {
    _subscription.cancel();
    super.dispose();
  }

  Future<void> _showErrorDetails() async {
    await showDialog<void>(
      context: context,
      builder: (context) => _SyncErrorDialog(initialStatus: _status),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final style = widget.style ?? Theme.of(context).appBarTheme.titleTextStyle;
    final label = switch (_status.state) {
      SyncState.idle => 'Chats',
      SyncState.connecting => 'Connecting…',
      SyncState.updating => 'Updating…',
    };
    final error = _status.error;

    final title = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_status.state != SyncState.idle) ...[
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 12),
        ],
        Flexible(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: style),
              if (error != null)
                Text(
                  error,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: colorScheme.error),
                ),
            ],
          ),
        ),
      ],
    );

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 200),
      child: error == null
          ? KeyedSubtree(key: ValueKey(_status.state), child: title)
          : Tooltip(
              key: const ValueKey('sync-error'),
              message: 'Show sync error',
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: _showErrorDetails,
                child: title,
              ),
            ),
    );
  }
}

/// Full sync error with a live countdown to the next automatic attempt.
class _SyncErrorDialog extends StatefulWidget {
  const _SyncErrorDialog({required this.initialStatus});

  final SyncStatus initialStatus;

  @override
  State<_SyncErrorDialog> createState() => _SyncErrorDialogState();
}

class _SyncErrorDialogState extends State<_SyncErrorDialog> {
  late SyncStatus _status = widget.initialStatus;
  late final StreamSubscription<SyncStatus> _subscription;
  late final Timer _countdownTimer;

  @override
  void initState() {
    super.initState();
    _subscription = HubEvents.syncState.listen((status) {
      if (!mounted) {
        return;
      }
      if (status.state == SyncState.connecting) {
        setState(() {
          _status = status;
        });
        return;
      }
      // Further events may arrive while the route animates out; popping
      // again would close the page underneath.
      _subscription.cancel();
      Navigator.of(context).pop();
    });
    _countdownTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _subscription.cancel();
    _countdownTimer.cancel();
    super.dispose();
  }

  String _retryLabel() {
    final retryAt = _status.retryAt;
    if (retryAt == null) {
      return 'Retrying…';
    }
    final seconds = retryAt.difference(DateTime.now()).inSeconds;
    return seconds <= 0 ? 'Retrying…' : 'Retrying in ${seconds}s';
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    return AlertDialog(
      title: const Text('Unable to sync'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(
            _status.errorDetails ?? _status.error ?? 'Unknown error',
            style: textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          Text(
            _retryLabel(),
            style: textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
        TextButton(
          onPressed: () => unawaited(Hub.retrySyncNow()),
          child: const Text('Retry now'),
        ),
      ],
    );
  }
}
