part of 'chat_room_page.dart';

@visibleForTesting
Widget sendStatusSlotForTesting({
  required ChatMessageSendState state,
  required VoidCallback onTapUnsent,
}) => _SendStatusSlot(state: state, onTapUnsent: onTapUnsent);

@visibleForTesting
Widget sendFailedCaptionForTesting({
  required ChatSendFailure? failure,
  required VoidCallback onTap,
}) => _SendFailedCaption(failure: failure, onTap: onTap);

@visibleForTesting
Widget unsentMessageActionsSheetForTesting({
  required ChatSendFailure? failure,
  required ValueChanged<String> onSelected,
  required ValueChanged<String> onReview,
  bool isChange = false,
}) => _UnsentMessageActionsSheet(
  failure: failure,
  isChange: isChange,
  onSelected: (action) => onSelected(action.name),
  onReview: onReview,
);

@visibleForTesting
Widget uploadProgressCaptionForTesting({required String transactionId}) =>
    _UploadProgressCaption(transactionId: transactionId);

/// Sits to the left of an outgoing bubble while the message is a local echo:
/// a spinner while sending, a quiet clock while the room's send queue is
/// paused, an error icon after failure. Nothing is rendered once the server
/// acknowledges the event.
class _SendStatusSlot extends StatelessWidget {
  static const double _width = 20;
  static const double _gap = 6;

  final ChatMessageSendState state;
  final VoidCallback onTapUnsent;

  const _SendStatusSlot({required this.state, required this.onTapUnsent});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final indicator = switch (state) {
      ChatMessageSendState.sending => Semantics(
        key: const ValueKey(ChatMessageSendState.sending),
        label: context.l10n.messageSending,
        child: SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(
            strokeWidth: 1.6,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      ChatMessageSendState.waiting => Semantics(
        key: const ValueKey(ChatMessageSendState.waiting),
        button: true,
        label: context.l10n.messageWaitingToSendShowOptions,
        child: GestureDetector(
          onTap: onTapUnsent,
          child: Icon(
            Icons.schedule_rounded,
            size: 16,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      ChatMessageSendState.failed => Semantics(
        key: const ValueKey(ChatMessageSendState.failed),
        button: true,
        label: context.l10n.messageNotDeliveredShowOptions,
        child: GestureDetector(
          onTap: onTapUnsent,
          child: Icon(Icons.error_rounded, size: 20, color: colorScheme.error),
        ),
      ),
    };
    // Only what can be pressed takes up the room of a touch target: a message
    // on its way should not make its row jump for the moment it takes.
    return MinTapTarget(
      minSize: state == ChatMessageSendState.sending
          ? Size.zero
          : const Size.square(kMinInteractiveDimension),
      alignment: AlignmentDirectional.centerEnd,
      child: Padding(
        padding: const EdgeInsetsDirectional.only(end: _gap),
        child: SizedBox(
          width: _width,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            transitionBuilder: (child, animation) => ScaleTransition(
              scale: animation,
              child: FadeTransition(opacity: animation, child: child),
            ),
            child: indicator,
          ),
        ),
      ),
    );
  }
}

/// How the attachment of an outgoing local echo is uploading, with a button
/// to stop it. It reads the transfer from [TransferStore], so it picks up
/// where it was after the room is left and opened again.
class _UploadProgressCaption extends StatelessWidget {
  final String transactionId;

  const _UploadProgressCaption({required this.transactionId});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Transfer?>(
      valueListenable: TransferStore.instance.watchUpload(transactionId),
      builder: (context, transfer, _) {
        if (transfer == null || !transfer.isPending) {
          return const SizedBox.shrink();
        }
        final theme = Theme.of(context);
        return Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      transferStatusLabel(context.l10n, transfer),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    if (transfer.isActive)
                      SizedBox(
                        width: 160,
                        child: TransferProgressBar(transfer: transfer),
                      ),
                  ],
                ),
              ),
              TransferActionButton(
                transfer: transfer,
                color: theme.colorScheme.onSurfaceVariant,
                onCancel: () => unawaited(_cancel(transfer.id)),
                onRetry: () => unawaited(_retry(transfer.id)),
              ),
            ],
          ),
        );
      },
    );
  }

  static Future<void> _cancel(String id) async {
    try {
      await TransferStore.instance.cancel(id);
    } on HubException {
      // It already ended; its final state arrives as an event.
    }
  }

  static Future<void> _retry(String id) async {
    try {
      await TransferStore.instance.retry(id);
    } on HubException {
      // The message stays marked unsent and offers its own retry.
    }
  }
}

/// Under a failed bubble: why it was held back where the user has more to do
/// than to retry, or that it can be retried.
class _SendFailedCaption extends StatelessWidget {
  final ChatSendFailure? failure;
  final VoidCallback onTap;

  const _SendFailedCaption({required this.failure, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final text = switch (failure) {
      ChatSendFailureIdentityChanged(:final users) when users.length == 1 =>
        l10n.messageHeldBackIdentityChanged(users.single.displayName),
      ChatSendFailureIdentityChanged(:final users) =>
        l10n.messageHeldBackIdentitiesChanged(users.length),
      null => l10n.messageNotDeliveredTapToRetry,
    };
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Text(
          text,
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
      ),
    );
  }
}

enum _UnsentMessageAction { retry, discard }

/// What the user can do about an unsent message. One held back by changed
/// identities says so first, with a way to each of their profiles, where the
/// verification can be withdrawn or done again.
class _UnsentMessageActionsSheet extends StatelessWidget {
  final ChatSendFailure? failure;

  /// What is unsent is a change of the message, like an edit, which
  /// discarding drops while the message stays.
  final bool isChange;
  final ValueChanged<_UnsentMessageAction> onSelected;
  final ValueChanged<String> onReview;

  const _UnsentMessageActionsSheet({
    required this.failure,
    required this.isChange,
    required this.onSelected,
    required this.onReview,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final changed = switch (failure) {
      ChatSendFailureIdentityChanged(:final users) => users,
      null => const <ChangedIdentity>[],
    };
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (changed.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                l10n.messageHeldBackIdentityChangedHint,
                style: textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            for (final user in changed)
              ListTile(
                key: ValueKey('held-back-review-${user.userId}'),
                leading: const Icon(Icons.gpp_maybe_outlined),
                title: Text(l10n.messageHeldBackReview(user.displayName)),
                onTap: () => onReview(user.userId),
              ),
          ],
          ListTile(
            leading: const Icon(Icons.refresh_rounded),
            title: Text(l10n.retry),
            onTap: () => onSelected(_UnsentMessageAction.retry),
          ),
          ListTile(
            leading: Icon(
              Icons.delete_outline_rounded,
              color: colorScheme.error,
            ),
            title: Text(
              isChange ? l10n.unsentChangeDiscard : l10n.delete,
              style: TextStyle(color: colorScheme.error),
            ),
            onTap: () => onSelected(_UnsentMessageAction.discard),
          ),
        ],
      ),
    );
  }
}
