import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/pages/knock_requests/knock_requests_controller.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/relative_timestamp.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/services/account_scope.dart';

/// Lists a room's pending requests to join for the members who may answer
/// them: who asks and why, with accepting (an invite), declining and
/// declining with a ban as far as the user's power level allows each.
///
/// Opening the page counts as seeing the requests, so the room's banner
/// stops announcing them.
class KnockRequestsPage extends StatefulWidget {
  final String roomId;

  @visibleForTesting
  final KnockRequestsSource? source;

  const KnockRequestsPage({super.key, required this.roomId, this.source});

  @override
  State<KnockRequestsPage> createState() => _KnockRequestsPageState();
}

class _KnockRequestsPageState extends State<KnockRequestsPage> {
  late final KnockRequestsController _controller = KnockRequestsController(
    widget.roomId,
    source: widget.source ?? KnockRequestsSource.of(context.account.hub),
  )..addListener(_markShownAsSeen);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _markShownAsSeen() {
    final unseen = _controller.unseen;
    if (unseen.isNotEmpty) {
      unawaited(_controller.markSeen(unseen));
    }
  }

  Future<void> _decline(KnockRequest request, KnockAnswer answer) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => DeclineKnockRequestDialog(
        controller: _controller,
        request: request,
        answer: answer,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.knockRequestsTitle)),
      body: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          final requests = _controller.requests;
          if (requests.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  l10n.knockRequestsEmpty,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            );
          }
          return ContentWidthPadding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            builder: (context, padding) => ListView.separated(
              padding: padding,
              itemCount: requests.length,
              separatorBuilder: (context, index) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final request = requests[index];
                return KnockRequestTile(
                  key: ValueKey(request.eventId),
                  request: request,
                  isBusy: _controller.isBusy(request),
                  failure: _controller.failureOf(request),
                  onAccept: () => unawaited(
                    _controller.answer(request, KnockAnswer.accept),
                  ),
                  onDecline: () =>
                      unawaited(_decline(request, KnockAnswer.decline)),
                  onBan: () => unawaited(_decline(request, KnockAnswer.ban)),
                );
              },
            ),
          );
        },
      ),
    );
  }
}

/// One request: who asks, when and why, with the answers the user may give.
class KnockRequestTile extends StatelessWidget {
  final KnockRequest request;
  final bool isBusy;
  final (KnockAnswer, HubException)? failure;
  final VoidCallback onAccept;
  final VoidCallback onDecline;
  final VoidCallback onBan;

  const KnockRequestTile({
    super.key,
    required this.request,
    required this.isBusy,
    required this.failure,
    required this.onAccept,
    required this.onDecline,
    required this.onBan,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final timestamp = request.timestamp;
    final reason = request.reason;
    final failure = this.failure;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Avatar(name: request.name, avatarUrl: request.avatarUrl),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      request.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleMedium,
                    ),
                    SelectableText(
                      request.userId,
                      maxLines: 1,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (timestamp != null)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(
                    formatRelativeTimestamp(timestamp, _today(), l10n),
                    style: textTheme.labelSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ),
          if (reason != null) ...[
            const SizedBox(height: 8),
            DecoratedBox(
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: SelectableText(reason, style: textTheme.bodyMedium),
              ),
            ),
          ],
          if (failure != null) ...[
            const SizedBox(height: 8),
            InlineError(knockAnswerFailureMessage(l10n, request, failure)),
          ],
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: [
              if (request.canBan)
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: colorScheme.error,
                  ),
                  onPressed: isBusy ? null : onBan,
                  child: Text(l10n.knockRequestsDeclineAndBan),
                ),
              if (request.canDecline)
                OutlinedButton(
                  onPressed: isBusy ? null : onDecline,
                  child: Text(l10n.knockRequestsDecline),
                ),
              if (request.canAccept)
                FilledButton(
                  onPressed: isBusy ? null : onAccept,
                  child: isBusy
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(l10n.knockRequestsAccept),
                ),
            ],
          ),
        ],
      ),
    );
  }

  static DateTime _today() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }
}

String knockAnswerFailureMessage(
  AppLocalizations l10n,
  KnockRequest request,
  (KnockAnswer, HubException) failure,
) {
  final (answer, error) = failure;
  final action = switch (answer) {
    KnockAnswer.accept => l10n.knockRequestsAcceptFailed(request.name),
    KnockAnswer.decline => l10n.knockRequestsDeclineFailed(request.name),
    KnockAnswer.ban => l10n.knockRequestsBanFailed(request.name),
  };
  return switch (error.code) {
    HubErrorCode.notFound => l10n.knockRequestsNoLongerPending,
    HubErrorCode.forbidden => l10n.membersActionForbidden(action),
    _ => hubErrorMessage(l10n, action, error),
  };
}

/// Confirms declining a request, optionally with a ban, and takes an
/// optional reason. The dialog stays open while the answer is sent and
/// explains a failure in place, keeping the reason for a retry.
class DeclineKnockRequestDialog extends StatefulWidget {
  final KnockRequestsController controller;
  final KnockRequest request;

  /// [KnockAnswer.decline] or [KnockAnswer.ban].
  final KnockAnswer answer;

  const DeclineKnockRequestDialog({
    super.key,
    required this.controller,
    required this.request,
    required this.answer,
  });

  @override
  State<DeclineKnockRequestDialog> createState() =>
      _DeclineKnockRequestDialogState();
}

class _DeclineKnockRequestDialogState extends State<DeclineKnockRequestDialog> {
  final TextEditingController _reasonController = TextEditingController();
  bool _isSubmitting = false;
  HubException? _error;

  bool get _bans => widget.answer == KnockAnswer.ban;

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting) return;
    setState(() {
      _isSubmitting = true;
      _error = null;
    });
    final error = await widget.controller.answer(
      widget.request,
      widget.answer,
      reason: _reasonController.text,
    );
    if (!mounted) return;
    if (error == null || error.code == HubErrorCode.sessionEnded) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _isSubmitting = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final request = widget.request;
    final error = _error;

    return PopScope(
      canPop: !_isSubmitting,
      child: AlertDialog(
        title: Text(
          _bans
              ? l10n.knockRequestsBanTitle(request.name)
              : l10n.knockRequestsDeclineTitle(request.name),
        ),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                _bans
                    ? l10n.knockRequestsBanDescription
                    : l10n.knockRequestsDeclineDescription,
              ),
              const SizedBox(height: 16),
              FocusReturn(
                busy: _isSubmitting,
                child: TextField(
                  key: const ValueKey('knock-decline-reason'),
                  controller: _reasonController,
                  enabled: !_isSubmitting,
                  autofocus: true,
                  maxLines: 3,
                  minLines: 1,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => unawaited(_submit()),
                  decoration: InputDecoration(
                    labelText: l10n.membersReason,
                    helperText: l10n.knockRequestsReasonHelp,
                  ),
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 12),
                InlineError(
                  knockAnswerFailureMessage(l10n, request, (
                    widget.answer,
                    error,
                  )),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _isSubmitting ? null : () => Navigator.of(context).pop(),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colorScheme.error,
              foregroundColor: colorScheme.onError,
            ),
            onPressed: _isSubmitting ? null : () => unawaited(_submit()),
            child: _isSubmitting
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(
                    error != null
                        ? l10n.retry
                        : _bans
                        ? l10n.knockRequestsDeclineAndBan
                        : l10n.knockRequestsDecline,
                  ),
          ),
        ],
      ),
    );
  }
}
