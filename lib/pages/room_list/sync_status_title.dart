import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/sync_indicator.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/services/account_scope.dart';

/// Shared by the single- and two-pane headers of an account so switching
/// layouts neither restarts the grace period nor loses the current status.
final _syncIndicatorOf = AccountPart<_FollowedSync>(
  _FollowedSync.new,
  dispose: (followed) => followed.end(),
);

class _FollowedSync {
  _FollowedSync(AccountScope account) {
    var receivedEvent = false;
    changes = account.events.syncState.listen((status) {
      receivedEvent = true;
      debouncer.add(status);
    });
    unawaited(
      account.hub.syncState().then(
        (status) {
          if (!receivedEvent) {
            debouncer.add(status);
          }
        },
        // The pushed `sync_state` stream will catch up.
        onError: (Object _) {},
      ),
    );
  }

  final debouncer = SyncIndicatorDebouncer();
  late final StreamSubscription<SyncStatus> changes;

  /// The title of a session that ended stays as it is until it is gone.
  void end() {
    unawaited(changes.cancel());
    debouncer.stop();
  }
}

SyncIndicatorDebouncer _syncIndicatorIn(BuildContext context) =>
    context.account.part(_syncIndicatorOf).debouncer;

/// Room list header title that doubles as a sync indicator, Telegram-style:
/// "Chats" when sync is idle, otherwise a small neutral spinner with
/// "Connecting…" or "Updating…", or "Not syncing" for errors that retrying
/// cannot fix. Errors never show in the header itself; tapping the title
/// while it is not "Chats" opens the details with a "Retry now" action.
class SyncStatusTitle extends StatelessWidget {
  const SyncStatusTitle({this.style, super.key});

  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SyncStatus>(
      valueListenable: _syncIndicatorIn(context),
      builder: (context, status, _) {
        final indicator = SyncIndicator.of(status);
        return AnimatedSwitcher(
          duration: Motion.of(context).short4,
          layoutBuilder: (currentChild, previousChildren) => Stack(
            alignment: AlignmentDirectional.centerStart,
            children: [...previousChildren, ?currentChild],
          ),
          child: KeyedSubtree(
            key: ValueKey(indicator),
            child: _SyncIndicatorLabel(indicator: indicator, style: style),
          ),
        );
      },
    );
  }
}

class _SyncIndicatorLabel extends StatelessWidget {
  const _SyncIndicatorLabel({required this.indicator, this.style});

  final SyncIndicator indicator;
  final TextStyle? style;

  Future<void> _showDetails(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (context) => const _SyncDetailsDialog(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final style = this.style ?? Theme.of(context).appBarTheme.titleTextStyle;
    final l10n = context.l10n;
    final label = Text(switch (indicator) {
      SyncIndicator.chats => l10n.roomListChats,
      SyncIndicator.connecting => l10n.syncConnectingTitle,
      SyncIndicator.updating => l10n.syncUpdatingTitle,
      SyncIndicator.notSyncing => l10n.syncNotSyncing,
    }, style: style);
    if (indicator == SyncIndicator.chats) {
      return label;
    }

    final leading = indicator == SyncIndicator.notSyncing
        ? Icon(
            Icons.info_outline,
            size: 18,
            color: colorScheme.onSurfaceVariant,
          )
        : SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: colorScheme.onSurfaceVariant,
            ),
          );
    return Tooltip(
      message: l10n.syncShowDetails,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => _showDetails(context),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            leading,
            const SizedBox(width: 12),
            Flexible(child: label),
          ],
        ),
      ),
    );
  }
}

/// Explains what the header indicator means, with the reason sync fails kept
/// low-key, its raw text only for those who asked for more error messages,
/// and a live countdown to the next automatic attempt when known.
/// Closes itself once sync is healthy again.
class _SyncDetailsDialog extends StatefulWidget {
  const _SyncDetailsDialog();

  @override
  State<_SyncDetailsDialog> createState() => _SyncDetailsDialogState();
}

class _SyncDetailsDialogState extends State<_SyncDetailsDialog>
    with AccountScoped {
  late final Timer _countdownTimer;

  late final SyncIndicatorDebouncer _syncIndicator = _syncIndicatorIn(context);

  @override
  void initState() {
    super.initState();
    _syncIndicator.addListener(_handleStatus);
    _countdownTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  void _handleStatus() {
    // Updates may arrive while the route animates out or sits below another
    // route; popping then would close something else.
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) {
      return;
    }
    if (_syncIndicator.indicator != SyncIndicator.chats) {
      setState(() {});
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  void dispose() {
    _syncIndicator.removeListener(_handleStatus);
    _countdownTimer.cancel();
    super.dispose();
  }

  String? _retryLabel(SyncStatus status, AppLocalizations l10n) {
    final retryAt = status.retryAt;
    if (status.persistent || retryAt == null) {
      return null;
    }
    final seconds = retryAt.difference(DateTime.now()).inSeconds;
    return seconds > 0 ? l10n.syncNextAttemptIn(seconds) : l10n.syncRetrying;
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final status = _syncIndicator.value;
    final indicator = SyncIndicator.of(status);
    final l10n = context.l10n;
    final errorCode = status.errorCode;
    final reason = errorCode == null
        ? null
        : describeSyncError(l10n, errorCode);
    final (title, summary) = switch (indicator) {
      SyncIndicator.notSyncing => (
        l10n.syncNotSyncing,
        reason ?? l10n.syncNotSyncingSummary,
      ),
      SyncIndicator.updating => (
        l10n.syncUpdatingDetailsTitle,
        l10n.syncUpdatingSummary,
      ),
      SyncIndicator.connecting || SyncIndicator.chats => (
        l10n.syncConnectingDetailsTitle,
        l10n.syncConnectingSummary,
      ),
    };
    final shownReason = indicator == SyncIndicator.notSyncing ? null : reason;
    final showMore =
        AppSettingsScope.maybeRead(context)?.showMoreErrorMessages ?? false;
    final details = showMore ? status.errorDetails : null;
    final retryLabel = _retryLabel(status, l10n);
    final mutedStyle = textTheme.bodySmall?.copyWith(
      color: colorScheme.onSurfaceVariant,
    );

    return AlertDialog(
      title: Text(title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(summary, style: textTheme.bodyMedium),
          for (final line in [?shownReason, ?details]) ...[
            const SizedBox(height: 12),
            SelectableText(line, style: mutedStyle),
          ],
          if (retryLabel != null) ...[
            const SizedBox(height: 16),
            Text(retryLabel, style: mutedStyle),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.close),
        ),
        FilledButton(
          onPressed: () => hub.windDown((account) => account.retrySyncNow()),
          child: Text(
            indicator == SyncIndicator.notSyncing
                ? l10n.syncCheckAgain
                : l10n.syncRetryNow,
          ),
        ),
      ],
    );
  }
}
