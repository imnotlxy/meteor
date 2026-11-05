import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/pages/devices_page.dart';
import 'package:meteor/pages/identity_reset_dialog.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/recovery_key_dialog_content.dart';

/// Shows the encryption status, manages key backup and lets the user verify
/// this device with a recovery key. Device-to-device verification lives in
/// [DevicesPage].
class EncryptionPage extends StatefulWidget {
  const EncryptionPage({super.key});

  @override
  State<EncryptionPage> createState() => _EncryptionPageState();
}

/// Outcome of a backup enable/reset request shown inside the dialog.
class _BackupResult {
  final String? recoveryKey;
  final String? error;

  const _BackupResult({this.recoveryKey, this.error});

  bool get success => error == null;
}

class _EncryptionPageState extends State<EncryptionPage> {
  final _recoveryKeyController = TextEditingController();
  late final StreamSubscription<VerificationStatus> _statusSubscription;
  late final Timer _statusRefreshTimer;

  VerificationStatus? _status;
  bool _isRecovering = false;
  bool _isEnablingBackup = false;
  bool _isResettingBackup = false;
  String Function(AppLocalizations)? _recoveryError;
  String? _lastStatusError;
  DateTime? _lastStatusErrorAt;

  @override
  void initState() {
    super.initState();
    _statusSubscription = HubEvents.verificationStatus.listen(_applyStatus);
    _refresh();
    _statusRefreshTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!mounted) return;
      _refreshIfNeeded();
    });
  }

  @override
  void dispose() {
    _statusSubscription.cancel();
    _statusRefreshTimer.cancel();
    _recoveryKeyController.dispose();
    super.dispose();
  }

  void _applyStatus(VerificationStatus status) {
    if (!mounted) return;
    setState(() {
      _status = status;
    });
    final error = status.error;
    if (error != null) {
      _showStatusErrorSnackBar(error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final needsVerification =
        status?.ownDeviceStatus != OwnDeviceVerificationStatus.verified;
    final recoveryKeyUse = status == null ? null : _recoveryKeyUse(status);

    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.encryptionTitle),
        actions: [
          IconButton(
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
            tooltip: context.l10n.encryptionRefresh,
          ),
        ],
      ),
      body: status == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              children: [
                const SizedBox(height: 8),
                _StatusSection(status: status),
                const Divider(),
                _BackupSection(
                  keyBackupState: status.keyBackupState,
                  recoveryState: status.recoveryState,
                  needsVerification: needsVerification,
                  isEnabling: _isEnablingBackup,
                  isResetting: _isResettingBackup,
                  onEnable: _showEnableBackupDialog,
                  onReset: _showResetBackupDialog,
                ),
                if (recoveryKeyUse != null) ...[
                  const Divider(),
                  _RecoveryKeySection(
                    controller: _recoveryKeyController,
                    use: recoveryKeyUse,
                    isLoading: _isRecovering,
                    error: _recoveryError?.call(context.l10n),
                    onSubmit: _recoverWithKey,
                  ),
                ],
                const Divider(),
                _DevicesLinkSection(
                  unverifiedOtherDeviceCount: status.devices
                      .where(
                        (device) =>
                            !device.isCurrentDevice && !device.isVerified,
                      )
                      .length,
                  onOpen: _openDevices,
                ),
                const Divider(),
                _DangerZoneSection(onResetIdentity: _showResetIdentityDialog),
                const SizedBox(height: 24),
              ],
            ),
    );
  }

  _RecoveryKeyUse? _recoveryKeyUse(VerificationStatus status) {
    if (status.ownDeviceStatus != OwnDeviceVerificationStatus.verified) {
      return _RecoveryKeyUse.verifyDevice;
    }
    if (status.keyBackupState == KeyBackupState.missingKey) {
      return _RecoveryKeyUse.restoreBackup;
    }
    if (status.recoveryState == RecoveryState.incomplete) {
      return _RecoveryKeyUse.restoreSecrets;
    }
    return null;
  }

  Future<void> _refresh() async {
    try {
      _applyStatus(await Hub.verificationStatus());
    } on HubException catch (error) {
      _showStatusErrorSnackBar(error.details);
    }
  }

  void _refreshIfNeeded() {
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    final status = _status;
    if (status == null ||
        status.ownDeviceStatus != OwnDeviceVerificationStatus.verified) {
      _refresh();
    }
  }

  Future<void> _openDevices() async {
    await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const DevicesPage()));
    if (mounted) _refresh();
  }

  Future<void> _showResetIdentityDialog() async {
    await IdentityResetDialog.show(context);
    if (mounted) _refresh();
  }

  Future<void> _recoverWithKey() async {
    final recoveryKey = _recoveryKeyController.text.trim();
    if (recoveryKey.isEmpty) {
      setState(() {
        _recoveryError = (l10n) => l10n.encryptionEnterRecoveryKey;
      });
      return;
    }

    setState(() {
      _isRecovering = true;
      _recoveryError = null;
    });
    HubException? error;
    try {
      await Hub.recoverWithKey(recoveryKey);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    setState(() {
      _isRecovering = false;
      _recoveryError = switch (error) {
        null => null,
        HubException(code: HubErrorCode.invalid) => (
          l10n,
        ) => l10n.encryptionRecoveryKeyRejected,
        final failure => (l10n) => hubErrorMessage(
          l10n,
          l10n.encryptionRecoveryFailed,
          failure,
        ),
      };
    });
    if (error == null) {
      _recoveryKeyController.clear();
      _showSnackBar(context.l10n.encryptionRecoveryKeyAccepted);
    }
    _refresh();
  }

  Future<void> _showEnableBackupDialog() async {
    final l10n = context.l10n;
    await _showBackupDialog(
      title: l10n.encryptionEnableBackup,
      idleMessage: l10n.encryptionEnableBackupMessage,
      loadingMessage: l10n.encryptionEnablingBackup,
      successMessage: l10n.encryptionSaveRecoveryKey,
      actionLabel: l10n.encryptionEnableBackup,
      destructive: false,
      run: _enableBackup,
    );
  }

  Future<void> _showResetBackupDialog() async {
    final l10n = context.l10n;
    await _showBackupDialog(
      title: l10n.encryptionResetBackup,
      idleMessage: l10n.encryptionResetBackupMessage,
      loadingMessage: l10n.encryptionResettingBackup,
      successMessage: l10n.encryptionSaveNewRecoveryKey,
      actionLabel: l10n.encryptionResetBackup,
      destructive: true,
      run: _resetBackup,
    );
  }

  Future<void> _showBackupDialog({
    required String title,
    required String idleMessage,
    required String loadingMessage,
    required String successMessage,
    required String actionLabel,
    required bool destructive,
    required Future<_BackupResult> Function() run,
  }) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        var isLoading = false;
        var copied = false;
        _BackupResult? result;

        return StatefulBuilder(
          // The new key is never shown again, so once the backup is being
          // created only the explicit button may close the dialog.
          builder: (context, setDialogState) => PopScope(
            canPop: !isLoading && result?.recoveryKey == null,
            child: AlertDialog(
              title: Text(title),
              content: RecoveryKeyDialogContent(
                isLoading: isLoading,
                recoveryKey: result?.recoveryKey,
                error: result?.error,
                idleMessage: idleMessage,
                loadingMessage: loadingMessage,
                successMessage: successMessage,
              ),
              actions: [
                TextButton(
                  onPressed: isLoading
                      ? null
                      : () => Navigator.of(dialogContext).pop(),
                  child: Text(
                    result?.recoveryKey != null
                        ? context.l10n.encryptionRecoveryKeySaved
                        : result?.success == true
                        ? context.l10n.close
                        : context.l10n.cancel,
                  ),
                ),
                if (result?.recoveryKey != null)
                  FilledButton.tonalIcon(
                    onPressed: () async {
                      await Clipboard.setData(
                        ClipboardData(text: result!.recoveryKey!),
                      );
                      if (!dialogContext.mounted) return;
                      setDialogState(() => copied = true);
                    },
                    icon: Icon(copied ? Icons.check : Icons.copy),
                    label: Text(
                      copied
                          ? context.l10n.encryptionRecoveryKeyCopiedLabel
                          : context.l10n.encryptionCopyKey,
                    ),
                  )
                else
                  FilledButton(
                    onPressed: isLoading
                        ? null
                        : () async {
                            setDialogState(() {
                              isLoading = true;
                              result = null;
                            });
                            final outcome = await run();
                            if (!dialogContext.mounted) return;
                            setDialogState(() {
                              isLoading = false;
                              result = outcome;
                            });
                          },
                    style: destructive
                        ? FilledButton.styleFrom(
                            backgroundColor: Theme.of(context)
                                .colorScheme
                                .error,
                            foregroundColor: Theme.of(context)
                                .colorScheme
                                .onError,
                          )
                        : null,
                    child: Text(actionLabel),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<_BackupResult> _enableBackup() async {
    setState(() {
      _isEnablingBackup = true;
    });
    try {
      return _BackupResult(recoveryKey: await Hub.enableBackup());
    } on HubException catch (error) {
      return _BackupResult(
        error: hubErrorMessage(
          context.l10n,
          context.l10n.encryptionEnableBackupFailed,
          error,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isEnablingBackup = false;
        });
      }
      _refresh();
    }
  }

  Future<_BackupResult> _resetBackup() async {
    setState(() {
      _isResettingBackup = true;
    });
    try {
      return _BackupResult(recoveryKey: await Hub.resetBackup());
    } on HubException catch (error) {
      return _BackupResult(
        error: hubErrorMessage(
          context.l10n,
          context.l10n.encryptionResetBackupFailed,
          error,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isResettingBackup = false;
        });
      }
      _refresh();
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _showStatusErrorSnackBar(String error) {
    if (!mounted) return;
    final now = DateTime.now();
    final lastShownAt = _lastStatusErrorAt;
    if (_lastStatusError == error &&
        lastShownAt != null &&
        now.difference(lastShownAt) < const Duration(seconds: 30)) {
      return;
    }

    _lastStatusError = error;
    _lastStatusErrorAt = now;
    showErrorSnackBar(
      context,
      context.l10n.encryptionStatusFailed,
      details: error,
      kind: ErrorVisibility.background,
    );
  }
}

/// Whether the backup works says nothing about the recovery state: that one
/// covers secret storage and every secret in it, of which the backup key is
/// just one.
class _BackupSection extends StatelessWidget {
  final KeyBackupState keyBackupState;
  final RecoveryState recoveryState;
  final bool needsVerification;
  final bool isEnabling;
  final bool isResetting;
  final VoidCallback onEnable;
  final VoidCallback onReset;

  const _BackupSection({
    required this.keyBackupState,
    required this.recoveryState,
    required this.needsVerification,
    required this.isEnabling,
    required this.isResetting,
    required this.onEnable,
    required this.onReset,
  });

  /// A new recovery key only protects the secrets this device holds, so with
  /// some missing it would leave them out of secret storage.
  bool get _canResetKey =>
      recoveryState == RecoveryState.enabled ||
      recoveryState == RecoveryState.disabled;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.encryptionBackup,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          switch (keyBackupState) {
            KeyBackupState.missingKey => _BackupMissingKey(
              needsVerification: needsVerification,
            ),
            KeyBackupState.unknown => InlineError(
              l10n.encryptionBackupStateUnknown,
            ),
            KeyBackupState.active => _BackupEnabled(
              canReset: _canResetKey,
              isResetting: isResetting,
              onReset: onReset,
            ),
            KeyBackupState.notSetUp => _BackupNotSetUp(
              isEnabling: isEnabling,
              isBusy: isEnabling || isResetting,
              onEnable: onEnable,
            ),
          },
        ],
      ),
    );
  }
}

/// The server holds a backup, so this device must get its key instead of
/// creating another backup, which the server would refuse.
class _BackupMissingKey extends StatelessWidget {
  final bool needsVerification;

  const _BackupMissingKey({required this.needsVerification});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          needsVerification
              ? l10n.encryptionBackupMissingKeyUnverifiedDescription
              : l10n.encryptionBackupMissingKeyDescription,
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Icon(
              Icons.key_off_outlined,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(l10n.encryptionBackupMissingKey)),
          ],
        ),
      ],
    );
  }
}

class _BackupEnabled extends StatelessWidget {
  final bool canReset;
  final bool isResetting;
  final VoidCallback onReset;

  const _BackupEnabled({
    required this.canReset,
    required this.isResetting,
    required this.onReset,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l10n.encryptionBackupEnabledDescription),
        const SizedBox(height: 12),
        Row(
          children: [
            Icon(Icons.check_circle, color: colorScheme.primary),
            const SizedBox(width: 8),
            Text(l10n.encryptionBackupEnabled),
          ],
        ),
        if (canReset) ...[
          const SizedBox(height: 12),
          FilledButton(
            onPressed: isResetting ? null : onReset,
            style: FilledButton.styleFrom(
              foregroundColor: colorScheme.onError,
              backgroundColor: colorScheme.error,
            ),
            child: isResetting
                ? const SizedBox(
                    height: 18,
                    width: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(l10n.encryptionResetBackup),
          ),
        ],
      ],
    );
  }
}

class _BackupNotSetUp extends StatelessWidget {
  final bool isEnabling;
  final bool isBusy;
  final VoidCallback onEnable;

  const _BackupNotSetUp({
    required this.isEnabling,
    required this.isBusy,
    required this.onEnable,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l10n.encryptionBackupDisabledDescription),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: isBusy ? null : onEnable,
          child: isEnabling
              ? const SizedBox(
                  height: 18,
                  width: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(l10n.encryptionEnableBackup),
        ),
      ],
    );
  }
}

class _StatusSection extends StatelessWidget {
  final VerificationStatus status;

  const _StatusSection({required this.status});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final verified =
        status.ownDeviceStatus == OwnDeviceVerificationStatus.verified;
    final l10n = context.l10n;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                verified ? Icons.verified_user : Icons.gpp_maybe_outlined,
                color: verified ? colorScheme.primary : colorScheme.error,
              ),
              const SizedBox(width: 12),
              Text(
                verified
                    ? l10n.encryptionDeviceVerified
                    : l10n.encryptionDeviceUnverified,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(l10n.encryptionRecoveryState(status.recoveryState.name)),
        ],
      ),
    );
  }
}

/// What entering the recovery key would do for this device.
enum _RecoveryKeyUse { verifyDevice, restoreBackup, restoreSecrets }

class _RecoveryKeySection extends StatelessWidget {
  final TextEditingController controller;
  final _RecoveryKeyUse use;
  final bool isLoading;
  final String? error;
  final VoidCallback onSubmit;

  const _RecoveryKeySection({
    required this.controller,
    required this.use,
    required this.isLoading,
    required this.error,
    required this.onSubmit,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final failure = error;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            use == _RecoveryKeyUse.verifyDevice
                ? l10n.encryptionVerifyWithRecoveryKey
                : l10n.encryptionRestoreBackupWithRecoveryKey,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(switch (use) {
            _RecoveryKeyUse.verifyDevice =>
              l10n.encryptionVerifyWithRecoveryKeyDescription,
            _RecoveryKeyUse.restoreBackup =>
              l10n.encryptionRestoreBackupWithRecoveryKeyDescription,
            _RecoveryKeyUse.restoreSecrets =>
              l10n.encryptionRestoreSecretsWithRecoveryKeyDescription,
          }),
          const SizedBox(height: 12),
          TextField(
            controller: controller,
            enabled: !isLoading,
            decoration: InputDecoration(labelText: l10n.encryptionRecoveryKey),
            obscureText: true,
            maxLines: 1,
          ),
          if (failure != null) ...[
            const SizedBox(height: 12),
            Semantics(liveRegion: true, child: InlineError(failure)),
          ],
          const SizedBox(height: 12),
          FilledButton(
            onPressed: isLoading ? null : onSubmit,
            child: isLoading
                ? const SizedBox(
                    height: 18,
                    width: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(
                    use == _RecoveryKeyUse.verifyDevice
                        ? l10n.encryptionVerify
                        : l10n.encryptionRestoreBackup,
                  ),
          ),
        ],
      ),
    );
  }
}

class _DevicesLinkSection extends StatelessWidget {
  final int unverifiedOtherDeviceCount;
  final VoidCallback onOpen;

  const _DevicesLinkSection({
    required this.unverifiedOtherDeviceCount,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final hasUnverified = unverifiedOtherDeviceCount > 0;
    final l10n = context.l10n;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.encryptionVerifyWithAnotherDevice,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(l10n.encryptionVerifyWithAnotherDeviceDescription),
          const SizedBox(height: 12),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              hasUnverified ? Icons.gpp_maybe_outlined : Icons.devices_outlined,
              color: hasUnverified ? colorScheme.error : null,
            ),
            title: Text(l10n.encryptionDevices),
            subtitle: Text(
              hasUnverified
                  ? l10n.encryptionUnverifiedDevices(unverifiedOtherDeviceCount)
                  : l10n.encryptionAllDevicesVerified,
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: onOpen,
          ),
        ],
      ),
    );
  }
}

/// Actions that cannot be undone, kept apart at the bottom of the page.
class _DangerZoneSection extends StatelessWidget {
  final VoidCallback onResetIdentity;

  const _DangerZoneSection({required this.onResetIdentity});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.encryptionDangerZone,
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(color: colorScheme.error),
          ),
          const SizedBox(height: 8),
          ListTile(
            contentPadding: EdgeInsets.zero,
            iconColor: colorScheme.error,
            textColor: colorScheme.error,
            leading: const Icon(Icons.restart_alt),
            title: Text(l10n.encryptionResetIdentity),
            subtitle: Text(
              l10n.encryptionResetIdentityDescription,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
            ),
            onTap: onResetIdentity,
          ),
        ],
      ),
    );
  }
}
