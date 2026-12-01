import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/widgets/transfer_progress.dart';
import 'package:meteor/services/account_scope.dart';

/// An app bar button that opens the list of every upload and download, so
/// transfers of rooms that are not open can still be followed and stopped.
/// It only appears while there is something to list.
class TransfersButton extends StatelessWidget {
  final TransferStore? store;

  const TransfersButton({super.key, this.store});

  @override
  Widget build(BuildContext context) {
    final store = this.store ?? context.account.transfers;
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        if (store.transfers.isEmpty) {
          return const SizedBox.shrink();
        }
        final active = store.activeCount;
        return IconButton(
          tooltip: context.l10n.transfersButtonTooltip(active),
          onPressed: () => showTransfersSheet(context, store: store),
          icon: Badge.count(
            count: active,
            isLabelVisible: active > 0,
            child: const Icon(Icons.swap_vert),
          ),
        );
      },
    );
  }
}

Future<void> showTransfersSheet(BuildContext context, {TransferStore? store}) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) =>
        TransfersSheet(store: store ?? context.account.transfers),
  );
}

class TransfersSheet extends StatelessWidget {
  final TransferStore store;

  const TransfersSheet({super.key, required this.store});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final transfers = store.transfers.reversed.toList(growable: false);
        final hasFinished = transfers.any((transfer) => transfer.isFinished);
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.7,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.transfersTitle,
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    if (hasFinished)
                      TextButton(
                        onPressed: () => unawaited(store.dismissFinished()),
                        child: Text(l10n.transfersClearFinished),
                      ),
                  ],
                ),
              ),
              if (transfers.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(l10n.transfersEmpty, textAlign: TextAlign.center),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.only(bottom: 16),
                    itemCount: transfers.length,
                    itemBuilder: (context, index) => _TransferTile(
                      key: ValueKey(transfers[index].id),
                      transfer: transfers[index],
                      store: store,
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _TransferTile extends StatelessWidget {
  final Transfer transfer;
  final TransferStore store;

  const _TransferTile({super.key, required this.transfer, required this.store});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final showDetails =
        AppSettingsScope.maybeRead(context)?.showMoreErrorMessages ?? false;
    final details = transfer.errorMessage;
    return ListTile(
      leading: Icon(switch (transfer.direction) {
        TransferDirection.upload => Icons.upload,
        TransferDirection.download => Icons.download,
      }),
      title: Text(
        transfer.fileName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            transferStatusLabel(context.l10n, transfer),
            style: transfer.phase == TransferPhase.failed
                ? TextStyle(color: theme.colorScheme.error)
                : null,
          ),
          if (showDetails && details != null)
            Text(details, style: theme.textTheme.bodySmall),
          if (transfer.isActive) ...[
            const SizedBox(height: 6),
            TransferProgressBar(transfer: transfer),
          ],
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TransferActionButton(
            transfer: transfer,
            onCancel: () => unawaited(_quietly(store.cancel(transfer.id))),
            onRetry: () => unawaited(_quietly(store.retry(transfer.id))),
          ),
          if (!transfer.isActive && transfer.canCancel)
            IconButton(
              tooltip: context.l10n.transferCancel,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.close),
              onPressed: () => unawaited(_quietly(store.cancel(transfer.id))),
            )
          else if (transfer.isFinished)
            IconButton(
              tooltip: context.l10n.transferDismiss,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.delete_outline),
              onPressed: () => unawaited(_quietly(store.dismiss(transfer.id))),
            ),
        ],
      ),
    );
  }

  /// The outcome of each action arrives as a transfer event, which this tile
  /// shows, so a failed command needs no message of its own.
  static Future<void> _quietly(Future<Object?> action) async {
    try {
      await action;
    } on HubException {
      return;
    }
  }
}
