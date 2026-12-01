import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/qr_login.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/qr_scanner_view.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/widgets/verification_flows_dialog.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:meteor/services/account_scope.dart';

/// Signs a new device in with the help of one that already is, over a QR
/// code one of them shows and the other scans (MSC4108). Both devices run
/// this page, each in its role: [QrLoginPage.signIn] on the new one, and
/// [QrLoginPage.letIn] on the signed-in one, which also has the user approve
/// the new device on the account's own page.
///
/// A device that can scan starts with its camera, and can show a code
/// instead when [canShow]; one that can't scan only shows.
class QrLoginPage extends StatefulWidget {
  const QrLoginPage.signIn({
    required String this.serverNameOrUrl,
    required this.canScan,
    required this.canShow,
    super.key,
  }) : assert(canScan || canShow);

  const QrLoginPage.letIn({
    required this.canScan,
    required this.canShow,
    super.key,
  }) : serverNameOrUrl = null,
       assert(canScan || canShow);

  /// The server the new device signs in to; null on the signed-in device.
  final String? serverNameOrUrl;

  /// Whether the server allows this device to scan and it has a camera.
  final bool canScan;
  final bool canShow;

  @override
  State<QrLoginPage> createState() => _QrLoginPageState();
}

class _QrLoginPageState extends State<QrLoginPage> {
  /// The account that lets the new device in. A device that signs in has
  /// none yet, and is shown this page outside of any session.
  late final AccountScope? _account = _isNewDevice
      ? null
      : AccountScope.of(context);
  late final StreamSubscription<QrLoginProgress> _progressSubscription;
  late bool _isScanning = widget.canScan;

  /// Stands for the start in flight, which leaving or switching clears: the
  /// answer then comes for nobody and its attempt is cancelled.
  Object? _starting;

  /// Progress can overtake the answer that names its attempt.
  final List<QrLoginProgress> _beforeAttemptKnown = [];
  int? _attempt;
  QrLoginProgress? _progress;

  /// Answers the scanner once it is known whether the code was one to use.
  Completer<bool>? _scanVerdict;

  /// Why the last code scanned was not taken.
  QrLoginFailure? _turnedAway;

  /// A new scanner for every round, as one that took a code is done.
  int _scanRound = 0;
  bool _checkCodeSent = false;

  bool get _isNewDevice => widget.serverNameOrUrl != null;

  @override
  void initState() {
    super.initState();
    // Looked up while the element is active, as the first use comes later.
    _account;
    _progressSubscription = HubEvents.qrLoginProgress.listen(_onProgress);
    if (!_isScanning) unawaited(_begin(null));
  }

  @override
  void dispose() {
    _progressSubscription.cancel();
    _abandonAttempt();
    super.dispose();
  }

  Future<void> _begin(Uint8List? scanned) async {
    final starting = _starting = Object();
    _beforeAttemptKnown.clear();
    try {
      final serverNameOrUrl = widget.serverNameOrUrl;
      // An attempt goes on in Rust until it ends or is cancelled, whoever
      // is in front, so the answer that names it is never dropped.
      final attempt = serverNameOrUrl == null
          ? await _account!.hub.acquire(
              (account) => account.qrLoginGrant(scanned: scanned),
              release: (attempt) => unawaited(Hub.qrLoginCancel(attempt)),
            )
          : await Hub.qrLoginStart(
              serverNameOrUrl: serverNameOrUrl,
              scanned: scanned,
            );
      if (_starting != starting) {
        unawaited(Hub.qrLoginCancel(attempt));
        return;
      }
      _starting = null;
      _attempt = attempt;
      final early = _beforeAttemptKnown.toList();
      _beforeAttemptKnown.clear();
      early.forEach(_onProgress);
    } on HubException catch (error) {
      if (_starting != starting) return;
      _starting = null;
      if (error.isSessionEnd) return;
      _apply(
        QrLoginProgress(
          attempt: -1,
          step: QrLoginStep.failed,
          failure: QrLoginFailure.error,
          errorCode: error.code,
        ),
      );
    }
  }

  void _onProgress(QrLoginProgress progress) {
    if (_starting != null) {
      _beforeAttemptKnown.add(progress);
    } else if (progress.attempt == _attempt) {
      _apply(progress);
    }
  }

  void _apply(QrLoginProgress progress) {
    if (!mounted) return;
    if (progress.isOver) {
      _attempt = null;
    }
    final verdict = _scanVerdict;
    if (verdict != null && progress.step != QrLoginStep.connecting) {
      _scanVerdict = null;
      final isTurnedAway =
          progress.failure == QrLoginFailure.notALoginCode ||
          progress.failure == QrLoginFailure.wrongKindOfCode;
      verdict.complete(!isTurnedAway);
      if (isTurnedAway) {
        setState(() {
          _turnedAway = progress.failure;
          _progress = null;
        });
        return;
      }
    }
    setState(() {
      _progress = progress;
      _checkCodeSent = false;
    });
    if (progress.step == QrLoginStep.openingVerification) {
      unawaited(_openApproval(progress));
    }
  }

  Future<bool> _onScanned(ScannedQrCode code) {
    final verdict = _scanVerdict = Completer<bool>();
    setState(() => _turnedAway = null);
    unawaited(_begin(code.bytes));
    return verdict.future;
  }

  Future<void> _openApproval(QrLoginProgress progress) async {
    final opened = await _showApprovalPage(progress);
    if (_attempt == progress.attempt) {
      unawaited(
        Hub.qrLoginVerificationOpened(progress.attempt, opened: opened),
      );
    }
  }

  /// In the system's browser and never in a web view of the app: the page
  /// takes the account's password, which is for the browser alone to see.
  Future<bool> _showApprovalPage(QrLoginProgress progress) async {
    final page = Uri.tryParse(progress.verificationUri ?? '');
    if (page == null) return false;
    try {
      return await launchUrl(page, mode: LaunchMode.externalApplication);
    } on PlatformException {
      return false;
    }
  }

  void _abandonAttempt() {
    _starting = null;
    final attempt = _attempt;
    _attempt = null;
    if (attempt != null) unawaited(Hub.qrLoginCancel(attempt));
    final verdict = _scanVerdict;
    _scanVerdict = null;
    verdict?.complete(true);
  }

  void _startOver({bool? scanning}) {
    _abandonAttempt();
    setState(() {
      _isScanning = scanning ?? _isScanning;
      _progress = null;
      _turnedAway = null;
      _scanRound++;
    });
    if (!_isScanning) unawaited(_begin(null));
  }

  void _sendCheckCode(String code) {
    final attempt = _attempt;
    if (attempt == null) return;
    setState(() => _checkCodeSent = true);
    unawaited(Hub.qrLoginCheckCode(attempt, code));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _isNewDevice ? l10n.qrLoginSignInEntry : l10n.qrLoginLetInEntry,
        ),
      ),
      body: SafeArea(child: _buildBody(context)),
    );
  }

  Widget _buildBody(BuildContext context) {
    final l10n = context.l10n;
    final progress = _progress;
    final step = progress?.step;
    if (progress != null && step == QrLoginStep.failed) {
      return StatusView.error(
        title: l10n.qrLoginFailedTitle,
        message: _describeFailure(l10n, progress, isNewDevice: _isNewDevice),
        onRetry: _startOver,
      );
    }
    if (step == QrLoginStep.done) {
      return StatusView(
        icon: Icons.check_circle_outline_rounded,
        title: _isNewDevice
            ? l10n.qrLoginSignedInTitle
            : l10n.qrLoginLetInDoneTitle,
        message: _isNewDevice ? null : l10n.qrLoginLetInDoneMessage,
        action: _isNewDevice
            ? null
            : FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(l10n.done),
              ),
      );
    }
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: _buildStep(context, progress),
        ),
      ),
    );
  }

  Widget _buildStep(BuildContext context, QrLoginProgress? progress) {
    final l10n = context.l10n;
    final step = progress?.step ?? QrLoginStep.connecting;
    if (_isScanning && step == QrLoginStep.connecting) {
      return _ScanStep(
        key: ValueKey(_scanRound),
        instructions: _isNewDevice
            ? l10n.qrLoginScanSignedInDevice
            : l10n.qrLoginScanNewDevice,
        turnedAway: switch (_turnedAway) {
          null => null,
          final failure => _describeTurnedAway(
            l10n,
            failure,
            isNewDevice: _isNewDevice,
          ),
        },
        onScanned: _onScanned,
        onShowInstead: widget.canShow
            ? () => _startOver(scanning: false)
            : null,
      );
    }
    final qrCode = progress?.qrCode;
    if (step == QrLoginStep.showingQr && qrCode != null) {
      return _Step(
        message: _isNewDevice
            ? l10n.qrLoginShowToSignedInDevice
            : l10n.qrLoginShowToNewDevice,
        children: [
          Center(
            child: VerificationQrCodeView(
              code: qrCode,
              semanticLabel: l10n.qrLoginQrCodeLabel,
            ),
          ),
          if (widget.canScan)
            TextButton.icon(
              onPressed: () => _startOver(scanning: true),
              icon: const Icon(Icons.qr_code_scanner_rounded),
              label: Text(l10n.qrLoginScanInstead),
            ),
        ],
      );
    }
    if (step == QrLoginStep.enteringCheckCode && !_checkCodeSent) {
      return _CheckCodeEntry(onEntered: _sendCheckCode);
    }
    final checkCode = progress?.checkCode;
    final userCode = _isNewDevice ? progress?.userCode : null;
    final isWaitingForUser =
        step == QrLoginStep.showingCheckCode ||
        step == QrLoginStep.waitingForApproval && _isNewDevice;
    return _Step(
      message: switch (step) {
        QrLoginStep.showingCheckCode => null,
        QrLoginStep.openingVerification || QrLoginStep.waitingForApproval =>
          _isNewDevice ? null : l10n.qrLoginApproveOnAccountPage,
        QrLoginStep.finishing =>
          _isNewDevice ? l10n.qrLoginSigningIn : l10n.qrLoginSettingUpNewDevice,
        QrLoginStep.confirming => l10n.qrLoginWaitingForOtherDevice,
        _ => l10n.qrLoginConnecting,
      },
      isBusy: !isWaitingForUser,
      children: [
        if (checkCode != null && step == QrLoginStep.showingCheckCode)
          _CodeToCompare(
            label: l10n.qrLoginCheckCodeLabel,
            code: checkCode,
            hint: l10n.qrLoginCheckCodeHint,
          ),
        if (userCode != null && step != QrLoginStep.finishing)
          _CodeToCompare(
            label: l10n.qrLoginUserCodeLabel,
            code: userCode,
            hint: l10n.qrLoginUserCodeHint,
          ),
        if (step == QrLoginStep.waitingForApproval &&
            !_isNewDevice &&
            progress != null)
          TextButton.icon(
            onPressed: () => unawaited(_showApprovalPage(progress)),
            icon: const Icon(Icons.open_in_new_rounded),
            label: Text(l10n.qrLoginOpenAccountPageAgain),
          ),
      ],
    );
  }
}

String _describeTurnedAway(
  AppLocalizations l10n,
  QrLoginFailure failure, {
  required bool isNewDevice,
}) => switch (failure) {
  QrLoginFailure.wrongKindOfCode when isNewDevice =>
    l10n.qrLoginCodeOfNewDevice,
  QrLoginFailure.wrongKindOfCode => l10n.qrLoginCodeOfSignedInDevice,
  _ => l10n.qrLoginNotALoginCode,
};

String _describeFailure(
  AppLocalizations l10n,
  QrLoginProgress progress, {
  required bool isNewDevice,
}) {
  final failure = progress.failure ?? QrLoginFailure.error;
  return switch (failure) {
    QrLoginFailure.cancelled => l10n.qrLoginCancelled,
    QrLoginFailure.otherDeviceCancelled => l10n.qrLoginOtherDeviceCancelled,
    QrLoginFailure.declined => l10n.qrLoginDeclined,
    QrLoginFailure.expired => l10n.qrLoginExpired,
    QrLoginFailure.insecure => l10n.qrLoginInsecure,
    QrLoginFailure.wrongCheckCode => l10n.qrLoginWrongCheckCode,
    QrLoginFailure.notALoginCode || QrLoginFailure.wrongKindOfCode =>
      _describeTurnedAway(l10n, failure, isNewDevice: isNewDevice),
    QrLoginFailure.unsupported => l10n.qrLoginUnsupported,
    QrLoginFailure.deviceAlreadyExists => l10n.qrLoginDeviceAlreadyExists,
    QrLoginFailure.deviceNotFound => l10n.qrLoginDeviceNotFound,
    QrLoginFailure.cannotOpenVerification => l10n.qrLoginCannotOpenAccountPage,
    QrLoginFailure.notVerified => l10n.qrLoginNotVerified,
    QrLoginFailure.otherDeviceFailed => l10n.qrLoginOtherDeviceFailed,
    QrLoginFailure.error => switch (progress.errorCode) {
      null || HubErrorCode.unknown => l10n.errorUnknown,
      final code => describeHubErrorCode(l10n, code),
    },
  };
}

/// What a step says, over what it shows, with a spinner while there is
/// nothing for the user to do but wait.
class _Step extends StatelessWidget {
  const _Step({this.message, this.isBusy = false, this.children = const []});

  final String? message;
  final bool isBusy;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final message = this.message;
    final content = [
      if (isBusy) const Center(child: CircularProgressIndicator()),
      if (message != null)
        Text(
          message,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyLarge,
        ),
      ...children,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, child) in content.indexed) ...[
          if (index > 0) const SizedBox(height: 24),
          child,
        ],
      ],
    );
  }
}

class _ScanStep extends StatelessWidget {
  const _ScanStep({
    required this.instructions,
    required this.turnedAway,
    required this.onScanned,
    required this.onShowInstead,
    super.key,
  });

  final String instructions;
  final String? turnedAway;
  final Future<bool> Function(ScannedQrCode code) onScanned;
  final VoidCallback? onShowInstead;

  @override
  Widget build(BuildContext context) {
    final turnedAway = this.turnedAway;
    return _Step(
      message: instructions,
      children: [
        SizedBox(
          height: 280,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: QrScannerView(
              onScanned: onScanned,
              notice: turnedAway == null ? null : _ScanNotice(turnedAway),
            ),
          ),
        ),
        if (onShowInstead != null)
          TextButton.icon(
            onPressed: onShowInstead,
            icon: const Icon(Icons.qr_code_2_rounded),
            label: Text(context.l10n.qrLoginShowInstead),
          ),
      ],
    );
  }
}

class _ScanNotice extends StatelessWidget {
  const _ScanNotice(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Text(
          message,
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: colorScheme.onErrorContainer),
        ),
      ),
    );
  }
}

/// A code one device shows for the user to enter or compare on the other.
class _CodeToCompare extends StatelessWidget {
  const _CodeToCompare({
    required this.label,
    required this.code,
    required this.hint,
  });

  final String label;
  final String code;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      color: colorScheme.surfaceContainer,
      borderRadius: BorderRadius.circular(20),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            Text(
              label,
              style: textTheme.labelLarge?.copyWith(color: colorScheme.primary),
            ),
            const SizedBox(height: 8),
            Text(
              code,
              textAlign: TextAlign.center,
              style: textTheme.displaySmall?.copyWith(
                letterSpacing: 6,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 8),
            Text(
              hint,
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Asks for the two digits the device that scanned shows.
class _CheckCodeEntry extends StatefulWidget {
  const _CheckCodeEntry({required this.onEntered});

  final ValueChanged<String> onEntered;

  @override
  State<_CheckCodeEntry> createState() => _CheckCodeEntryState();
}

class _CheckCodeEntryState extends State<_CheckCodeEntry> {
  static const _digits = 2;
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (_controller.text.length == _digits) widget.onEntered(_controller.text);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return _Step(
      message: l10n.qrLoginEnterCheckCode,
      children: [
        Center(
          child: SizedBox(
            width: 160,
            child: TextField(
              controller: _controller,
              autofocus: true,
              textAlign: TextAlign.center,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(_digits),
              ],
              style: Theme.of(context).textTheme.headlineMedium
                  ?.copyWith(letterSpacing: 6),
              decoration: InputDecoration(
                labelText: l10n.qrLoginCheckCodeLabel,
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
          ),
        ),
        Center(
          child: FilledButton(
            onPressed: _controller.text.length == _digits ? _submit : null,
            child: Text(l10n.loginContinue),
          ),
        ),
      ],
    );
  }
}
