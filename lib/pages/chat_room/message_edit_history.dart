part of 'chat_room_page.dart';

/// Opens the edit history of a message: a dialog on wide layouts and a bottom
/// sheet on compact ones.
///
/// [pendingEdit] is the message while its bubble shows an edit that is still
/// being sent, which the homeserver does not know yet.
Future<void> _showMessageEditHistory(
  BuildContext context, {
  required Future<MessageEditHistory> Function() load,
  ChatMessage? pendingEdit,
  ValueChanged<String>? onMentionTap,
}) {
  if (MediaQuery.widthOf(context) < kTwoPaneBreakpoint) {
    return showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.heightOf(sheetContext) * 0.8,
        ),
        child: _MessageEditHistoryView(
          load: load,
          pendingEdit: pendingEdit,
          onMentionTap: onMentionTap,
          showsCloseButton: false,
        ),
      ),
    );
  }
  return showDialog<void>(
    context: context,
    builder: (_) => Dialog(
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 640),
        child: _MessageEditHistoryView(
          load: load,
          pendingEdit: pendingEdit,
          onMentionTap: onMentionTap,
          showsCloseButton: true,
        ),
      ),
    ),
  );
}

/// Every version of a message, newest first, each rendered like the bubble
/// renders its text. A failed load stays in the view with a retry button.
class _MessageEditHistoryView extends StatefulWidget {
  final Future<MessageEditHistory> Function() load;
  final ChatMessage? pendingEdit;
  final ValueChanged<String>? onMentionTap;

  /// Dialogs need one; sheets close by dragging or tapping outside.
  final bool showsCloseButton;

  const _MessageEditHistoryView({
    required this.load,
    required this.pendingEdit,
    required this.onMentionTap,
    required this.showsCloseButton,
  });

  @override
  State<_MessageEditHistoryView> createState() =>
      _MessageEditHistoryViewState();
}

class _MessageEditHistoryViewState extends State<_MessageEditHistoryView> {
  late Future<MessageEditHistory> _history = widget.load();

  void _retry() {
    setState(() {
      _history = widget.load();
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsetsDirectional.fromSTEB(
            24,
            widget.showsCloseButton ? 16 : 0,
            widget.showsCloseButton ? 12 : 24,
            8,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  l10n.messageEditHistory,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              if (widget.showsCloseButton)
                IconButton(
                  tooltip: l10n.close,
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
            ],
          ),
        ),
        Flexible(
          child: FutureBuilder<MessageEditHistory>(
            future: _history,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return _MessageEditHistoryError(
                  error: asHubException(snapshot.error!),
                  onRetry: _retry,
                );
              }
              final history = snapshot.data;
              if (history == null) {
                return const Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              final pendingEdit = widget.pendingEdit;
              final versions = [
                if (pendingEdit != null)
                  MessageVersion(
                    eventId: pendingEdit.id,
                    timestamp: pendingEdit.timestamp,
                    body: pendingEdit.body,
                    formattedBody: pendingEdit.formattedBody,
                    isCurrent: true,
                  ),
                ...history.versions,
              ];
              return ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                itemCount: versions.length,
                separatorBuilder: (_, _) => const SizedBox(height: 12),
                itemBuilder: (context, index) => _MessageVersionTile(
                  version: versions[index],
                  isPending: pendingEdit != null && index == 0,
                  isOriginal: index == versions.length - 1,
                  onMentionTap: widget.onMentionTap,
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _MessageVersionTile extends StatelessWidget {
  final MessageVersion version;

  /// An edit still being sent, whose time is not known yet.
  final bool isPending;
  final bool isOriginal;
  final ValueChanged<String>? onMentionTap;

  const _MessageVersionTile({
    required this.version,
    required this.isPending,
    required this.isOriginal,
    required this.onMentionTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final local = version.timestamp.toLocal();
    final timeLabel = isPending
        ? l10n.messageSending
        : '${DateFormat.yMMMd(l10n.localeName).format(local)} '
              '${formatMessageTime(local)}';
    final badges = [
      if (version.isCurrent) l10n.messageVersionCurrent,
      if (isOriginal) l10n.messageVersionOriginal,
    ];
    final bodyStyle = textTheme.bodyLarge!.copyWith(
      color: colorScheme.onSurface,
    );
    final placeholderStyle = bodyStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        // Dialogs and sheets are drawn in the container colors already.
        color: colorScheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    timeLabel,
                    style: textTheme.labelMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                for (final badge in badges)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(start: 6),
                    child: _MessageVersionBadge(label: badge),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            if (version.isUnableToDecrypt)
              Text(l10n.messagePreviewUnableToDecrypt, style: placeholderStyle)
            else if (version.body.trim().isEmpty &&
                version.formattedBody == null)
              Text(l10n.messageVersionNoText, style: placeholderStyle)
            else
              _MessageText(
                text: version.body,
                formattedText: version.formattedBody,
                style: bodyStyle,
                onMentionTap: onMentionTap,
                mentionColor: Color.lerp(
                  colorScheme.primary,
                  colorScheme.surface,
                  0.72,
                ),
                linkColor: colorScheme.primary,
                selectable: true,
                spoilerScope: 'edit-history:${version.eventId}',
              ),
          ],
        ),
      ),
    );
  }
}

class _MessageVersionBadge extends StatelessWidget {
  final String label;

  const _MessageVersionBadge({required this.label});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(color: colorScheme.onSecondaryContainer),
        ),
      ),
    );
  }
}

/// The raw error is only shown with "Show more error messages" on.
class _MessageEditHistoryError extends StatelessWidget {
  final HubException error;
  final VoidCallback onRetry;

  const _MessageEditHistoryError({required this.error, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final showDetails =
        AppSettingsScope.maybeOf(context)?.showMoreErrorMessages ?? false;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline, color: colorScheme.error, size: 32),
          const SizedBox(height: 12),
          Text(
            hubErrorMessage(l10n, l10n.messageEditHistoryLoadFailed, error),
            textAlign: TextAlign.center,
            style: textTheme.bodyLarge,
          ),
          if (showDetails) ...[
            const SizedBox(height: 4),
            SelectableText(
              error.details,
              textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 12),
          FilledButton.tonal(onPressed: onRetry, child: Text(l10n.retry)),
        ],
      ),
    );
  }
}
