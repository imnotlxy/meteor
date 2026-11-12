import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/app_lock_labels.dart';
import 'package:meteor/pages/app_lock/pin_pad.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/widgets/inline_error.dart';

/// What a locked app shows instead of everything else: the PIN pad, the
/// fingerprint or face button where the user turned that on, and the way out
/// for someone who forgot the PIN. It needs an [AppLockScope] and a
/// [Navigator] of its own above it.
class AppLockScreen extends StatefulWidget {
  const AppLockScreen({this.onCancel, super.key});

  /// Where what is locked can be given up, as sharing into the app can, the
  /// screen gets a close button that does this.
  final VoidCallback? onCancel;

  @override
  State<AppLockScreen> createState() => _AppLockScreenState();
}

class _AppLockScreenState extends State<AppLockScreen> {
  late final AppLifecycleListener _lifecycle;
  bool _wasWrong = false;

  /// The system prompt comes up by itself once each time the lock shuts or
  /// the app returns; after that only the button brings it back.
  bool _offeredBiometrics = false;
  bool _isAskingBiometrics = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onHide: () => _offeredBiometrics = false,
      onResume: _offerBiometrics,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _offerBiometrics();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _offerBiometrics() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final isOnScreen =
        lifecycle == null || lifecycle == AppLifecycleState.resumed;
    if (_offeredBiometrics ||
        !isOnScreen ||
        !AppLockScope.of(context).canUnlockWithBiometrics) {
      return;
    }
    _offeredBiometrics = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_unlockWithBiometrics());
      }
    });
  }

  Future<void> _unlockWithBiometrics() async {
    if (_isAskingBiometrics) {
      return;
    }
    final l10n = context.l10n;
    _isAskingBiometrics = true;
    try {
      await AppLockScope.of(context).unlockWithBiometrics(
        reason: l10n.appLockUnlockReason,
        cancelLabel: l10n.cancel,
      );
    } finally {
      _isAskingBiometrics = false;
    }
  }

  Future<void> _submit(String pin) async {
    final result = await AppLockScope.of(context).unlockWithPin(pin);
    if (mounted) {
      setState(() => _wasWrong = result == PinUnlockResult.wrong);
    }
  }

  Future<void> _forgotPin() async {
    final controller = AppLockScope.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => const _ForgotPinDialog(),
    );
    if (confirmed == true) {
      await controller.signOutEverywhere();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppLockScope.of(context);
    final Widget body;
    if (controller.signOut != AppLockSignOut.none ||
        (controller.signOutOwed && controller.canSignOut)) {
      body = _SignOutProgress(
        failed: controller.signOut == AppLockSignOut.failed,
        onRetry: controller.signOutEverywhere,
      );
    } else if (controller.signOutOwed) {
      body = _OpenAppNotice(afterWrongPins: controller.remainingAttempts == 0);
    } else {
      body = _buildPinEntry(context, controller);
    }
    final onCancel = widget.onCancel;
    return Scaffold(
      appBar: onCancel == null
          ? null
          : AppBar(leading: CloseButton(onPressed: onCancel)),
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: FittedBox(fit: BoxFit.scaleDown, child: body),
          ),
        ),
      ),
    );
  }

  static const _noticeWidth = 320.0;

  Widget _buildPinEntry(BuildContext context, AppLockController controller) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final kind = controller.biometricKind;
    final String? attemptsText = controller.countingFailed
        ? l10n.appLockStorageNotWritable
        : _wasWrong
        ? l10n.appLockWrongPin(controller.remainingAttempts)
        : controller.failedAttempts > 0
        ? l10n.appLockAttemptsLeft(controller.remainingAttempts)
        : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.lock_outline, size: 40, color: colorScheme.primary),
        const SizedBox(height: 16),
        Text(l10n.appLockEnterPin, style: theme.textTheme.titleLarge),
        ConstrainedBox(
          // The screen is scaled down to fit, so a notice left to be one long
          // line would shrink the keys with it.
          constraints: const BoxConstraints(
            minHeight: 56,
            maxWidth: _noticeWidth,
          ),
          child: Center(
            child: attemptsText == null
                ? null
                : Semantics(
                    liveRegion: true,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        attemptsText,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colorScheme.error,
                        ),
                      ),
                    ),
                  ),
          ),
        ),
        PinPad(
          length: AppLockController.pinLength,
          onCompleted: _submit,
          corner: controller.canUnlockWithBiometrics && kind != null
              // A tooltip alone leaves the button without a name for screen
              // readers on some platforms.
              ? Semantics(
                  container: true,
                  label: l10n.appLockUnlockWith(biometricName(l10n, kind)),
                  button: true,
                  onTap: _unlockWithBiometrics,
                  excludeSemantics: true,
                  child: IconButton(
                    key: const ValueKey('app-lock-biometrics'),
                    tooltip: l10n.appLockUnlockWith(biometricName(l10n, kind)),
                    iconSize: 32,
                    onPressed: _unlockWithBiometrics,
                    icon: Icon(biometricIcon(kind)),
                  ),
                )
              : null,
          footer: controller.canSignOut
              ? Padding(
                  padding: const EdgeInsets.only(top: 24),
                  child: TextButton(
                    onPressed: _forgotPin,
                    child: Text(l10n.appLockForgotPin),
                  ),
                )
              : null,
        ),
      ],
    );
  }
}

class _ForgotPinDialog extends StatelessWidget {
  const _ForgotPinDialog();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(l10n.appLockForgotPin),
      constraints: const BoxConstraints(maxWidth: 560),
      content: Text(l10n.appLockForgotPinMessage),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l10n.appLockSignOut),
        ),
      ],
    );
  }
}

/// Shown while every account is signed out, and when that did not work:
/// nothing retries by itself, the user says when.
class _SignOutProgress extends StatelessWidget {
  const _SignOutProgress({required this.failed, required this.onRetry});

  final bool failed;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (!failed) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 24),
          Text(l10n.appLockSigningOut),
        ],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InlineError(l10n.appLockSignOutFailed),
        const SizedBox(height: 24),
        FilledButton(onPressed: onRetry, child: Text(l10n.appLockSignOutRetry)),
      ],
    );
  }
}

/// The share extension cannot sign accounts out, so once that is owed it
/// sends the user to the app, which does.
class _OpenAppNotice extends StatelessWidget {
  const _OpenAppNotice({required this.afterWrongPins});

  /// Whether the last wrong PIN brought this about, and not a sign-out the
  /// app began and did not finish.
  final bool afterWrongPins;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.lock_outline, size: 40, color: theme.colorScheme.error),
        const SizedBox(height: 16),
        Text(
          afterWrongPins
              ? context.l10n.appLockOpenApp
              : context.l10n.appLockOpenAppToSignOut,
          style: theme.textTheme.bodyLarge,
        ),
      ],
    );
  }
}
