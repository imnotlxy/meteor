import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/theme/app_theme.dart';

/// The app-wide verification dialog. It lists every flow the hub tracks,
/// whoever started it: requests to answer or withdraw, the QR code for the
/// other device to scan, the emoji comparison, and each outcome until the
/// user dismisses it. Closes itself
/// once no flow is left.
class VerificationFlowsDialog extends StatefulWidget {
  final ValueListenable<List<VerificationFlow>> flows;

  const VerificationFlowsDialog({required this.flows, super.key});

  @override
  State<VerificationFlowsDialog> createState() =>
      _VerificationFlowsDialogState();
}

class _VerificationFlowsDialogState extends State<VerificationFlowsDialog> {
  final Set<String> _busyKeys = {};
  final Map<String, String> _errors = {};
  bool _isClosing = false;

  @override
  void initState() {
    super.initState();
    widget.flows.addListener(_handleChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _handleChanged());
  }

  @override
  void dispose() {
    widget.flows.removeListener(_handleChanged);
    super.dispose();
  }

  void _handleChanged() {
    if (widget.flows.value.isNotEmpty || _isClosing) {
      if (mounted) setState(() {});
      return;
    }
    _isClosing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _closeDialogRoute(context);
    });
  }

  Future<void> _run(
    VerificationFlow flow,
    Future<void> Function({required String userId, required String flowId})
    action,
  ) async {
    final key = _keyOf(flow);
    setState(() {
      _busyKeys.add(key);
      _errors.remove(key);
    });
    HubException? error;
    try {
      await action(userId: flow.userId, flowId: flow.flowId);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    setState(() {
      _busyKeys.remove(key);
      if (error != null) _errors[key] = describeHubError(context.l10n, error);
    });
  }

  @override
  Widget build(BuildContext context) {
    final flows = widget.flows.value;
    final l10n = context.l10n;

    // Every flow has its own cancel or dismiss button; closing the dialog
    // with Escape or Back would leave a running verification without UI.
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(switch (flows) {
          [final flow] => _title(l10n, flow),
          _ => l10n.verificationRequestsTitle(flows.length),
        }),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, flow) in flows.indexed) ...[
                  if (index > 0) const Divider(height: 24),
                  _VerificationFlowEntry(
                    flow: flow,
                    isBusy: _busyKeys.contains(_keyOf(flow)),
                    error: _errors[_keyOf(flow)],
                    onAccept: () =>
                        unawaited(_run(flow, Hub.acceptSasVerification)),
                    onStart: () =>
                        unawaited(_run(flow, Hub.startSasComparison)),
                    onCancel: () =>
                        unawaited(_run(flow, Hub.cancelSasVerification)),
                    onConfirm: () =>
                        unawaited(_run(flow, Hub.confirmSasVerification)),
                    onMismatch: () =>
                        unawaited(_run(flow, Hub.mismatchSasVerification)),
                    onConfirmScan: () =>
                        unawaited(_run(flow, Hub.confirmQrVerification)),
                    onDenyScan: () =>
                        unawaited(_run(flow, Hub.denyQrVerification)),
                    onDismiss: () =>
                        unawaited(_run(flow, Hub.dismissSasVerification)),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Closes the dialog route that hosts [context], even when another dialog was
/// pushed on top of it in the meantime (a plain `pop` would close that one).
void _closeDialogRoute(BuildContext context) {
  final route = ModalRoute.of(context);
  if (route == null || !route.isActive) return;
  final navigator = Navigator.of(context);
  if (route.isCurrent) {
    navigator.pop();
  } else {
    navigator.removeRoute(route);
  }
}

String _keyOf(VerificationFlow flow) => '${flow.userId}\n${flow.flowId}';

String _title(AppLocalizations l10n, VerificationFlow flow) =>
    switch (flow.state) {
      VerificationFlowState.requested when !flow.weStarted =>
        l10n.verificationRequestsTitle(1),
      VerificationFlowState.requested ||
      VerificationFlowState.ready => l10n.verificationWaitingTitle,
      VerificationFlowState.showingQrCode => l10n.verificationQrTitle,
      VerificationFlowState.qrScanned => l10n.verificationQrScannedTitle,
      VerificationFlowState.readyToCompare ||
      VerificationFlowState.confirmed => l10n.sasCompareEmojis,
      VerificationFlowState.done => l10n.verificationDoneTitle,
      VerificationFlowState.cancelled =>
        flow.cancellation?.title(l10n) ?? l10n.verificationCancelledTitle,
    };

class _VerificationFlowEntry extends StatelessWidget {
  final VerificationFlow flow;
  final bool isBusy;
  final String? error;
  final VoidCallback onAccept;
  final VoidCallback onStart;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;
  final VoidCallback onMismatch;
  final VoidCallback onConfirmScan;
  final VoidCallback onDenyScan;
  final VoidCallback onDismiss;

  const _VerificationFlowEntry({
    required this.flow,
    required this.isBusy,
    required this.error,
    required this.onAccept,
    required this.onStart,
    required this.onCancel,
    required this.onConfirm,
    required this.onMismatch,
    required this.onConfirmScan,
    required this.onDenyScan,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final error = this.error;
    final qrCode = flow.qrCode;
    final l10n = context.l10n;
    final party = flow.isSelfVerification ? 'self' : 'user';

    final message = switch (flow.state) {
      VerificationFlowState.requested when !flow.weStarted =>
        l10n.verificationIncomingRequest(flow.userId, flow.deviceId),
      VerificationFlowState.requested when flow.isSelfVerification =>
        l10n.sasAcceptOnOtherDevice,
      VerificationFlowState.requested => l10n.verificationWaitingForUser(
        flow.userId,
      ),
      VerificationFlowState.ready => l10n.verificationWaitingToStart,
      VerificationFlowState.showingQrCode => l10n.verificationQrScanPrompt(
        party,
        flow.userId,
      ),
      VerificationFlowState.qrScanned => l10n.verificationQrScannedPrompt(
        party,
        flow.userId,
      ),
      VerificationFlowState.readyToCompare => null,
      VerificationFlowState.confirmed => l10n.sasWaitingForOtherDevice,
      VerificationFlowState.done => l10n.verificationDone(party, flow.userId),
      VerificationFlowState.cancelled =>
        flow.cancellation?.description(l10n) ?? l10n.verificationCancelledByYou,
    };

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (flow.state != VerificationFlowState.requested) ...[
          _FlowParty(flow: flow),
          const SizedBox(height: 8),
        ],
        if (message != null)
          _isWaiting ? _WaitingMessage(message) : Text(message),
        if (qrCode != null) ...[
          const SizedBox(height: 12),
          Center(child: VerificationQrCodeView(code: qrCode)),
        ],
        if (flow.emojis.isNotEmpty) ...[
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final emoji in flow.emojis)
                _EmojiChip(
                  symbol: emoji.symbol,
                  description: emoji.description,
                ),
            ],
          ),
        ],
        if (error != null) ...[
          const SizedBox(height: 8),
          Text(error, style: TextStyle(color: colorScheme.error)),
        ],
        const SizedBox(height: 8),
        OverflowBar(
          alignment: MainAxisAlignment.end,
          spacing: 8,
          children: _actions(context),
        ),
      ],
    );
  }

  /// Whether the next step is up to the other side.
  bool get _isWaiting => switch (flow.state) {
    VerificationFlowState.requested => flow.weStarted,
    VerificationFlowState.ready => !flow.canStart,
    VerificationFlowState.confirmed => true,
    _ => false,
  };

  List<Widget> _actions(BuildContext context) {
    final l10n = context.l10n;
    final cancel = TextButton(
      onPressed: isBusy ? null : onCancel,
      child: Text(
        flow.state == VerificationFlowState.requested && !flow.weStarted
            ? l10n.verificationDecline
            : l10n.cancel,
      ),
    );
    return switch (flow.state) {
      VerificationFlowState.requested when !flow.weStarted => [
        cancel,
        _PrimaryButton(
          isBusy: isBusy,
          onPressed: onAccept,
          label: l10n.verificationAccept,
        ),
      ],
      VerificationFlowState.ready when flow.canStart => [
        cancel,
        _PrimaryButton(
          isBusy: isBusy,
          onPressed: onStart,
          label: l10n.verificationStartSas,
        ),
      ],
      VerificationFlowState.requested ||
      VerificationFlowState.ready => [cancel],
      VerificationFlowState.showingQrCode => [
        cancel,
        if (flow.canStart)
          TextButton(
            onPressed: isBusy ? null : onStart,
            child: Text(l10n.verificationUseEmojiInstead),
          ),
      ],
      VerificationFlowState.qrScanned => [
        TextButton(
          onPressed: isBusy ? null : onDenyScan,
          child: Text(l10n.verificationQrScanDeny),
        ),
        _PrimaryButton(
          isBusy: isBusy,
          onPressed: onConfirmScan,
          label: l10n.verificationQrScanConfirm,
        ),
      ],
      VerificationFlowState.readyToCompare => [
        cancel,
        TextButton(
          onPressed: isBusy ? null : onMismatch,
          child: Text(l10n.sasTheyDontMatch),
        ),
        _PrimaryButton(
          isBusy: isBusy,
          onPressed: onConfirm,
          label: l10n.sasTheyMatch,
        ),
      ],
      VerificationFlowState.confirmed => [cancel],
      VerificationFlowState.done || VerificationFlowState.cancelled => [
        _PrimaryButton(isBusy: isBusy, onPressed: onDismiss, label: l10n.ok),
      ],
    };
  }
}

class _WaitingMessage extends StatelessWidget {
  final String message;

  const _WaitingMessage(this.message);

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        const SizedBox.square(
          dimension: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        const SizedBox(width: 12),
        Expanded(child: Text(message)),
      ],
    );
  }
}

/// Who the flow verifies, once the other device is known.
class _FlowParty extends StatelessWidget {
  final VerificationFlow flow;

  const _FlowParty({required this.flow});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final lines = [
      if (!flow.isSelfVerification) l10n.sasUser(flow.userId),
      if (flow.deviceId.isNotEmpty) l10n.sasDevice(flow.deviceId),
    ];
    return Text(lines.join('\n'), style: Theme.of(context).textTheme.bodySmall);
  }
}

class _PrimaryButton extends StatelessWidget {
  final bool isBusy;
  final VoidCallback onPressed;
  final String label;

  const _PrimaryButton({
    required this.isBusy,
    required this.onPressed,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      onPressed: isBusy ? null : onPressed,
      child: isBusy
          ? const SizedBox(
              height: 18,
              width: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(label),
    );
  }
}

class _EmojiChip extends StatelessWidget {
  final String symbol;
  final String description;

  const _EmojiChip({required this.symbol, required this.description});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 76,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(symbol, style: Theme.of(context).textTheme.headlineMedium),
          const SizedBox(height: 4),
          Text(
            description,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

/// A verification QR code with its quiet zone, as large as fits up to
/// [_maxSide], in whole logical pixels per module so no seams show between
/// them.
class VerificationQrCodeView extends StatelessWidget {
  final VerificationQrCode code;

  const VerificationQrCodeView({required this.code, super.key});

  static const _quietZone = 4;
  static const _maxSide = 280.0;

  @override
  Widget build(BuildContext context) {
    final colors = QrCodeColors.of(context);
    final modulesPerSide = code.size + 2 * _quietZone;
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth.isFinite
            ? constraints.maxWidth.clamp(0.0, _maxSide)
            : _maxSide;
        final modulePixels = (available / modulesPerSide).floorToDouble().clamp(
          1.0,
          double.infinity,
        );
        final side = modulePixels * modulesPerSide;
        return Semantics(
          label: context.l10n.verificationQrCodeLabel,
          image: true,
          child: CustomPaint(
            size: Size.square(side),
            painter: _QrCodePainter(
              code: code,
              quietZone: _quietZone,
              modulePixels: modulePixels,
              module: colors.module,
              background: colors.background,
            ),
          ),
        );
      },
    );
  }
}

class _QrCodePainter extends CustomPainter {
  final VerificationQrCode code;
  final int quietZone;
  final double modulePixels;
  final Color module;
  final Color background;

  const _QrCodePainter({
    required this.code,
    required this.quietZone,
    required this.modulePixels,
    required this.module,
    required this.background,
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = background);
    final dark = Path();
    for (var row = 0; row < code.size; row++) {
      for (var column = 0; column < code.size; column++) {
        if (!code.isDark(row, column)) continue;
        dark.addRect(
          Rect.fromLTWH(
            (column + quietZone) * modulePixels,
            (row + quietZone) * modulePixels,
            modulePixels,
            modulePixels,
          ),
        );
      }
    }
    canvas.drawPath(
      dark,
      Paint()
        ..color = module
        ..isAntiAlias = false,
    );
  }

  @override
  bool shouldRepaint(_QrCodePainter oldDelegate) =>
      oldDelegate.code != code ||
      oldDelegate.modulePixels != modulePixels ||
      oldDelegate.module != module ||
      oldDelegate.background != background;
}
