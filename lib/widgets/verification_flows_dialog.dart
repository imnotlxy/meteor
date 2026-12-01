import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/qr_scanner_view.dart';
import 'package:meteor/widgets/step_transition.dart';
import 'package:meteor/services/account_scope.dart';

/// The app-wide verification dialog. It lists every flow the hub tracks,
/// whoever started it: requests to answer or withdraw, the QR code for the
/// other device to scan, the camera to scan the other device's code with,
/// the emoji comparison, and each outcome until the user dismisses it.
/// Closes itself once no flow is left.
class VerificationFlowsDialog extends StatefulWidget {
  final ValueListenable<List<VerificationFlow>> flows;

  const VerificationFlowsDialog({required this.flows, super.key});

  @override
  State<VerificationFlowsDialog> createState() =>
      _VerificationFlowsDialogState();
}

class _VerificationFlowsDialogState extends State<VerificationFlowsDialog>
    with AccountScoped {
  final Set<String> _busyKeys = {};
  final Map<String, String> _errors = {};

  /// Flows whose user chose to scan the other device's code.
  final Set<String> _scanning = {};

  /// Why the code each flow's camera read last was turned away, shown over
  /// the picture until a different code is read.
  final Map<String, String> _turnedAway = {};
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
    final scannable = {
      for (final flow in widget.flows.value)
        if (flow.canScanQrCode) _keyOf(flow),
    };
    _scanning.retainAll(scannable);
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
    if (!mounted || (error?.isSessionEnd ?? false)) return;
    setState(() {
      _busyKeys.remove(key);
      if (error != null) _errors[key] = describeHubError(context.l10n, error);
    });
  }

  Future<void> _accept({
    required String userId,
    required String flowId,
  }) async => hub.acceptSasVerification(
    userId: userId,
    flowId: flowId,
    canScanQrCode: await canScanQrCodes(),
  );

  void _setScanning(VerificationFlow flow, bool scanning) {
    final key = _keyOf(flow);
    setState(() {
      _errors.remove(key);
      _turnedAway.remove(key);
      if (scanning) {
        _scanning.add(key);
      } else {
        _scanning.remove(key);
      }
    });
  }

  /// Hands [code] to the flow and answers whether it was taken; a code
  /// turned away leaves the camera reading.
  Future<bool> _scanned(VerificationFlow flow, ScannedQrCode code) async {
    final key = _keyOf(flow);
    setState(() {
      _busyKeys.add(key);
      _errors.remove(key);
      _turnedAway.remove(key);
    });
    QrScanResult? result;
    HubException? error;
    try {
      result = await hub.scanQrVerification(
        userId: flow.userId,
        flowId: flow.flowId,
        code: code.bytes,
      );
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted || (error?.isSessionEnd ?? false)) return true;
    final l10n = context.l10n;
    final turnedAway = switch (result) {
      QrScanResult.notVerificationCode => l10n.verificationScanNotACode,
      QrScanResult.otherVerification => l10n.verificationScanOtherVerification,
      _ => null,
    };
    setState(() {
      _busyKeys.remove(key);
      if (turnedAway != null) {
        _turnedAway[key] = turnedAway;
        return;
      }
      _scanning.remove(key);
      if (error != null) _errors[key] = describeHubError(l10n, error);
    });
    return turnedAway == null;
  }

  /// Which step of [flow] the dialog shows: what changes within one, like
  /// the busy state of a button or an error, does not make it another.
  Object _stepOf(VerificationFlow flow) =>
      (flow.state, _scanning.contains(_keyOf(flow)), flow.emojis.isEmpty);

  @override
  Widget build(BuildContext context) {
    final flows = widget.flows.value;
    final l10n = context.l10n;

    // Every flow has its own cancel or dismiss button; closing the dialog
    // with Escape or Back would leave a running verification without UI.
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: _StepTitle(switch (flows) {
          [final flow] when _scanning.contains(_keyOf(flow)) =>
            l10n.verificationQrTitle,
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
                  StepTransition(
                    key: ValueKey(_keyOf(flow)),
                    step: _stepOf(flow),
                    child: _VerificationFlowEntry(
                      flow: flow,
                      isBusy: _busyKeys.contains(_keyOf(flow)),
                      error: _errors[_keyOf(flow)],
                      isScanning: _scanning.contains(_keyOf(flow)),
                      turnedAway: _turnedAway[_keyOf(flow)],
                      onAccept: () => unawaited(_run(flow, _accept)),
                      onScan: () => _setScanning(flow, true),
                      onStopScanning: () => _setScanning(flow, false),
                      onScanned: (code) => _scanned(flow, code),
                      onStart: () =>
                          unawaited(_run(flow, hub.startSasComparison)),
                      onCancel: () =>
                          unawaited(_run(flow, hub.cancelSasVerification)),
                      onConfirm: () =>
                          unawaited(_run(flow, hub.confirmSasVerification)),
                      onMismatch: () =>
                          unawaited(_run(flow, hub.mismatchSasVerification)),
                      onConfirmScan: () =>
                          unawaited(_run(flow, hub.confirmQrVerification)),
                      onDenyScan: () =>
                          unawaited(_run(flow, hub.denyQrVerification)),
                      onDismiss: () =>
                          unawaited(_run(flow, hub.dismissSasVerification)),
                    ),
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

/// Cancels every flow of [account] that is under way, for an account the
/// user switched away from: nobody answers it there any more, and the other
/// side would wait for it until it timed out. It asks Rust for the flows
/// rather than going by what the dialog shows, which may not have caught up
/// with a flow that just started. Nobody waits for the cancels, and none
/// tells the user anything, the dialog having closed with the session.
///
/// On a phone the account stopped before the user interface hears of the
/// switch, and Rust cancelled its flows before that; what is sent here then
/// finds no session, which is no failure.
void cancelVerificationsUnderWay(AccountHub account) => account.windDown((
  account,
) async {
  final status = await account.verificationStatus();
  await Future.wait([
    for (final flow in status.flows)
      if (!flow.isOver)
        account.cancelSasVerification(userId: flow.userId, flowId: flow.flowId),
  ]);
});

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
      VerificationFlowState.confirmed when flow.emojis.isEmpty =>
        l10n.verificationWaitingTitle,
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
  final bool isScanning;
  final String? turnedAway;
  final VoidCallback onAccept;
  final VoidCallback onScan;
  final VoidCallback onStopScanning;
  final Future<bool> Function(ScannedQrCode code) onScanned;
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
    required this.isScanning,
    required this.turnedAway,
    required this.onAccept,
    required this.onScan,
    required this.onStopScanning,
    required this.onScanned,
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
      _ when isScanning => l10n.verificationScanPrompt(party, flow.userId),
      VerificationFlowState.requested when !flow.weStarted =>
        l10n.verificationIncomingRequest(flow.userId, flow.deviceId),
      VerificationFlowState.requested when flow.isSelfVerification =>
        l10n.sasAcceptOnOtherDevice,
      VerificationFlowState.requested => l10n.verificationWaitingForUser(
        flow.userId,
      ),
      VerificationFlowState.ready when flow.canScanQrCode && flow.canStart =>
        l10n.verificationChooseMethod(party, flow.userId),
      VerificationFlowState.ready when flow.canScanQrCode =>
        l10n.verificationScanOnly(party, flow.userId),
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
        if (flow.state == VerificationFlowState.done) ...[
          const Center(child: _DoneMark()),
          const SizedBox(height: 12),
        ],
        if (flow.state != VerificationFlowState.requested) ...[
          _FlowParty(flow: flow),
          const SizedBox(height: 8),
        ],
        if (message != null)
          _isWaiting ? _WaitingMessage(message) : Text(message),
        if (isScanning) ...[
          const SizedBox(height: 12),
          SizedBox(
            height: 280,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: QrScannerView(
                onScanned: onScanned,
                notice: switch (turnedAway) {
                  final reason? => _TurnedAwayReason(reason),
                  null => null,
                },
              ),
            ),
          ),
        ] else if (qrCode != null) ...[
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
        MotionReveal(
          pace: RevealPace.strip,
          child: error == null
              ? null
              : Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    error,
                    style: TextStyle(color: colorScheme.error),
                  ),
                ),
        ),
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
    VerificationFlowState.ready => !flow.canStart && !flow.canScanQrCode,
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
    final scan = _PrimaryButton(
      isBusy: isBusy,
      onPressed: onScan,
      label: l10n.verificationScanTheirCode,
    );
    return switch (flow.state) {
      _ when isScanning => [
        cancel,
        TextButton(
          onPressed: isBusy ? null : onStopScanning,
          child: Text(l10n.verificationScanBack),
        ),
      ],
      VerificationFlowState.ready when flow.canScanQrCode => [
        cancel,
        if (flow.canStart)
          TextButton(
            onPressed: isBusy ? null : onStart,
            child: Text(l10n.verificationStartSas),
          ),
        scan,
      ],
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
        if (flow.canScanQrCode)
          TextButton(
            onPressed: isBusy ? null : onScan,
            child: Text(l10n.verificationScanTheirCode),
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

/// The title of the dialog, which changes along with the steps.
class _StepTitle extends StatelessWidget {
  final String title;

  const _StepTitle(this.title);

  @override
  Widget build(BuildContext context) =>
      StepTransition(step: title, child: Text(title));
}

/// Marks a verification that succeeded. It grows in when the flow gets
/// there while the dialog is open.
class _DoneMark extends StatefulWidget {
  const _DoneMark();

  static const double hiddenScale = 0.6;

  @override
  State<_DoneMark> createState() => _DoneMarkState();
}

class _DoneMarkState extends State<_DoneMark>
    with SingleTickerProviderStateMixin {
  /// Only there while it grows.
  AnimationController? _growth;
  CurvedAnimation? _scale;

  /// Whether it was there before its first build, which decides whether it
  /// grows at all.
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final duration = Motion.of(context).short4;
    if (_started) {
      if (duration == Duration.zero) {
        _release();
      }
      return;
    }
    _started = true;
    if (duration == Duration.zero || !StepTransition.isArriving(context)) {
      return;
    }
    // It grows once its step shows, not while that step is out of sight.
    final wait = StepTransition.fadeOutOf(Motion.of(context));
    final total = wait + duration;
    final growth = AnimationController(vsync: this, duration: total)
      ..addStatusListener(_onStatusChanged);
    _growth = growth;
    _scale = CurvedAnimation(
      parent: growth,
      curve: Interval(
        wait.inMicroseconds / total.inMicroseconds,
        1,
        curve: Motion.enter,
      ),
    );
    growth.forward();
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isCompleted) {
      setState(_release);
    }
  }

  void _release() {
    _scale?.dispose();
    _growth?.dispose();
    _scale = null;
    _growth = null;
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scale = _scale;
    return ScaleTransition(
      scale: scale == null
          ? kAlwaysCompleteAnimation
          : scale.drive(Tween(begin: _DoneMark.hiddenScale, end: 1)),
      child: Icon(
        Icons.verified,
        size: 48,
        color: Theme.of(context).colorScheme.primary,
      ),
    );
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

  /// Says what the code is for when it is not one for verifying.
  final String? semanticLabel;

  const VerificationQrCodeView({
    required this.code,
    this.semanticLabel,
    super.key,
  });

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
          label: semanticLabel ?? context.l10n.verificationQrCodeLabel,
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

/// Why the code just read was turned away, over the camera's picture.
class _TurnedAwayReason extends StatelessWidget {
  const _TurnedAwayReason(this.reason);

  final String reason;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colorScheme.errorContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Text(
            reason,
            style: TextStyle(color: colorScheme.onErrorContainer),
          ),
        ),
      ),
    );
  }
}
