import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/sas_verification_dialog_content.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';

/// Lists every pending emoji verification request: incoming ones can be
/// accepted or declined, our own outgoing ones can be withdrawn. Closes itself
/// once no request is left or an emoji comparison becomes active.
class PendingVerificationRequestsDialog extends StatefulWidget {
  final ValueListenable<List<PendingSasVerificationRequest>> requests;
  final ValueListenable<SasVerification?> activeSas;

  const PendingVerificationRequestsDialog({
    required this.requests,
    required this.activeSas,
    super.key,
  });

  @override
  State<PendingVerificationRequestsDialog> createState() =>
      _PendingVerificationRequestsDialogState();
}

class _PendingVerificationRequestsDialogState
    extends State<PendingVerificationRequestsDialog> {
  final Set<String> _busyFlowIds = {};
  final Map<String, String> _errors = {};
  bool _isClosing = false;

  @override
  void initState() {
    super.initState();
    widget.requests.addListener(_handleChanged);
    widget.activeSas.addListener(_handleChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _handleChanged());
  }

  @override
  void dispose() {
    widget.requests.removeListener(_handleChanged);
    widget.activeSas.removeListener(_handleChanged);
    super.dispose();
  }

  void _handleChanged() {
    final shouldClose =
        widget.requests.value.isEmpty || widget.activeSas.value != null;
    if (!shouldClose || _isClosing) {
      if (mounted) setState(() {});
      return;
    }
    _isClosing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) closeDialogRoute(context);
    });
  }

  Future<void> _run(
    PendingSasVerificationRequest request,
    Future<void> Function() action,
  ) async {
    setState(() {
      _busyFlowIds.add(request.flowId);
      _errors.remove(request.flowId);
    });
    HubException? error;
    try {
      await action();
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    setState(() {
      _busyFlowIds.remove(request.flowId);
      if (error != null) {
        _errors[request.flowId] = describeHubError(context.l10n, error);
      }
    });
  }

  void _accept(PendingSasVerificationRequest request) {
    unawaited(
      _run(
        request,
        () => Hub.acceptSasVerification(
          userId: request.userId,
          flowId: request.flowId,
        ),
      ),
    );
  }

  void _cancel(PendingSasVerificationRequest request) {
    unawaited(
      _run(
        request,
        () => Hub.cancelSasVerificationRequest(
          userId: request.userId,
          flowId: request.flowId,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final requests = widget.requests.value;
    final l10n = context.l10n;
    final title = switch (requests) {
      [final request] when request.weStarted => l10n.verificationWaitingTitle,
      _ => l10n.verificationRequestsTitle(requests.length),
    };

    return AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, request) in requests.indexed) ...[
                if (index > 0) const Divider(height: 24),
                _PendingRequestEntry(
                  request: request,
                  isBusy: _busyFlowIds.contains(request.flowId),
                  error: _errors[request.flowId],
                  onAccept: () => _accept(request),
                  onCancel: () => _cancel(request),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _PendingRequestEntry extends StatelessWidget {
  final PendingSasVerificationRequest request;
  final bool isBusy;
  final String? error;
  final VoidCallback onAccept;
  final VoidCallback onCancel;

  const _PendingRequestEntry({
    required this.request,
    required this.isBusy,
    required this.error,
    required this.onAccept,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final error = this.error;
    final l10n = context.l10n;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          request.weStarted
              ? l10n.verificationWaitingForUser(request.userId)
              : l10n.verificationIncomingRequest(
                  request.userId,
                  request.deviceId,
                ),
        ),
        if (error != null) ...[
          const SizedBox(height: 8),
          Text(error, style: TextStyle(color: colorScheme.error)),
        ],
        const SizedBox(height: 8),
        OverflowBar(
          alignment: MainAxisAlignment.end,
          spacing: 8,
          children: [
            TextButton(
              onPressed: isBusy ? null : onCancel,
              child: Text(
                request.weStarted ? l10n.cancel : l10n.verificationDecline,
              ),
            ),
            if (!request.weStarted)
              FilledButton(
                onPressed: isBusy ? null : onAccept,
                child: isBusy
                    ? const SizedBox(
                        height: 18,
                        width: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(l10n.verificationAccept),
              ),
          ],
        ),
      ],
    );
  }
}
