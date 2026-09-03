import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/sas_verification_dialog_content.dart';

/// Lets the user verify this Matrix device through recovery or emoji SAS.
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
  bool _isStartingSas = false;
  bool _isConfirming = false;
  final _activeSasNotifier = ValueNotifier<SasVerification?>(null);
  final _isStartingSasNotifier = ValueNotifier<bool>(false);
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
    _activeSasNotifier.dispose();
    _isStartingSasNotifier.dispose();
    super.dispose();
  }

  void _applyStatus(VerificationStatus status) {
    if (!mounted) return;
    setState(() {
      _status = status;
    });
    _activeSasNotifier.value = status.activeSas;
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

    return Scaffold(
      appBar: AppBar(
        title: const Text('Encryption'),
        actions: [
          IconButton(
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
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
                  recoveryState: status.recoveryState,
                  isEnabling: _isEnablingBackup,
                  isResetting: _isResettingBackup,
                  onEnable: _showEnableBackupDialog,
                  onReset: _showResetBackupDialog,
                ),
                if (needsVerification) ...[
                  const Divider(),
                  _RecoveryKeySection(
                    controller: _recoveryKeyController,
                    isLoading: _isRecovering,
                    onSubmit: _recoverWithKey,
                  ),
                ],
                const Divider(),
                if (status.activeSas != null)
                  _SasSection(
                    sas: status.activeSas!,
                    isConfirming: _isConfirming,
                    onOpen: _showSasVerificationDialog,
                  )
                else
                  _DeviceListSection(
                    devices: status.devices,
                    isStarting: _isStartingSas,
                    onStart: _showSasVerificationDialogForDevice,
                  ),
                const SizedBox(height: 24),
              ],
            ),
    );
  }

  Future<void> _refresh() async {
    try {
      _applyStatus(await Hub.verificationStatus());
    } on HubException catch (error) {
      _showStatusErrorSnackBar(error.message);
    }
  }

  void _refreshIfNeeded() {
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    final status = _status;
    if (status == null ||
        status.activeSas != null ||
        _isStartingSas ||
        _isConfirming ||
        status.ownDeviceStatus != OwnDeviceVerificationStatus.verified) {
      _refresh();
    }
  }

  Future<void> _recoverWithKey() async {
    final recoveryKey = _recoveryKeyController.text.trim();
    if (recoveryKey.isEmpty) {
      _showSnackBar('Enter your recovery key');
      return;
    }

    setState(() {
      _isRecovering = true;
    });
    String? error;
    try {
      await Hub.recoverWithKey(recoveryKey);
    } on HubException catch (exception) {
      error = exception.message;
    }
    if (!mounted) return;
    setState(() {
      _isRecovering = false;
    });
    if (error == null) {
      _recoveryKeyController.clear();
      _showSnackBar('Recovery key accepted');
    } else {
      _showSnackBar(error);
    }
    _refresh();
  }

  Future<void> _showEnableBackupDialog() async {
    await _showBackupDialog(
      title: 'Enable backup',
      idleMessage: 'Create a recovery key for this account.',
      loadingMessage: 'Generating encrypted backup...',
      successMessage: 'Save this recovery key now. It will not be shown again.',
      actionLabel: 'Enable backup',
      destructive: false,
      run: _enableBackup,
    );
  }

  Future<void> _showResetBackupDialog() async {
    await _showBackupDialog(
      title: 'Reset backup',
      idleMessage: 'Replace your current backup and create a new recovery key.',
      loadingMessage: 'Resetting encrypted backup...',
      successMessage:
          'Save this new recovery key now. It will not be shown again.',
      actionLabel: 'Reset backup',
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
      builder: (dialogContext) {
        var isLoading = false;
        _BackupResult? result;

        return StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: Text(title),
            content: _BackupDialogContent(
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
                child: Text(result?.success == true ? 'Close' : 'Cancel'),
              ),
              if (result?.recoveryKey != null)
                FilledButton.tonalIcon(
                  onPressed: () => _copyRecoveryKey(result!.recoveryKey!),
                  icon: const Icon(Icons.copy),
                  label: const Text('Copy key'),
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
                          backgroundColor: Theme.of(context).colorScheme.error,
                          foregroundColor: Theme.of(context)
                              .colorScheme
                              .onError,
                        )
                      : null,
                  child: Text(actionLabel),
                ),
            ],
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
      return _BackupResult(error: error.message);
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
      return _BackupResult(error: error.message);
    } finally {
      if (mounted) {
        setState(() {
          _isResettingBackup = false;
        });
      }
      _refresh();
    }
  }

  void _copyRecoveryKey(String recoveryKey) {
    Clipboard.setData(ClipboardData(text: recoveryKey));
    _showSnackBar('Recovery key copied');
  }

  Future<void> _showSasVerificationDialogForDevice(String deviceId) async {
    setState(() {
      _isStartingSas = true;
    });
    _isStartingSasNotifier.value = true;
    unawaited(_startSas(deviceId));
    await _showSasVerificationDialog();
  }

  Future<void> _startSas(String deviceId) async {
    String? error;
    try {
      await Hub.startSasVerification(deviceId);
    } on HubException catch (exception) {
      error = exception.message;
    }
    if (!mounted) return;
    setState(() {
      _isStartingSas = false;
    });
    _isStartingSasNotifier.value = false;
    if (error != null) {
      _showSnackBar(error);
    } else {
      _refresh();
    }
  }

  Future<void> _showSasVerificationDialog() async {
    unawaited(Hub.pollSasVerification());
    final pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(Hub.pollSasVerification());
    });

    try {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) {
          var isConfirming = false;
          var isWaitingForOtherDevice = false;
          var didFinishVerification = false;
          String? error;

          return StatefulBuilder(
            builder: (context, setDialogState) => ValueListenableBuilder<bool>(
              valueListenable: _isStartingSasNotifier,
              builder: (context, isStarting, child) => ValueListenableBuilder(
                valueListenable: _activeSasNotifier,
                builder: (context, sas, child) {
                  if (sas?.state == SasVerificationState.done &&
                      !didFinishVerification) {
                    didFinishVerification = true;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (!dialogContext.mounted) return;
                      Navigator.of(dialogContext).pop();
                      _showSnackBar('Emoji verification confirmed');
                    });
                  }
                  final canConfirm =
                      sas?.state == SasVerificationState.readyToCompare &&
                      sas?.emojis.isNotEmpty == true &&
                      !isWaitingForOtherDevice;

                  return AlertDialog(
                    title: const Text('Compare emojis'),
                    content: SasVerificationDialogContent(
                      sas: sas,
                      error: error,
                      isStarting: isStarting,
                      isWaitingForOtherDevice: isWaitingForOtherDevice,
                    ),
                    actions: [
                      TextButton(
                        onPressed: () {
                          unawaited(Hub.cancelSasVerification());
                          Navigator.of(dialogContext).pop();
                        },
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        onPressed: canConfirm && !isConfirming
                            ? () async {
                                setDialogState(() {
                                  isConfirming = true;
                                  error = null;
                                });
                                final confirmError = await _confirmSas();
                                if (!dialogContext.mounted) return;
                                if (confirmError == null) {
                                  unawaited(Hub.pollSasVerification());
                                  setDialogState(() {
                                    isConfirming = false;
                                    isWaitingForOtherDevice = true;
                                  });
                                  return;
                                }
                                setDialogState(() {
                                  isConfirming = false;
                                  error = confirmError;
                                });
                              }
                            : null,
                        child: isConfirming
                            ? const SizedBox(
                                height: 18,
                                width: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Text(
                                isWaitingForOtherDevice
                                    ? 'Waiting'
                                    : 'They Match',
                              ),
                      ),
                    ],
                  );
                },
              ),
            ),
          );
        },
      );
    } finally {
      pollTimer.cancel();
      _refresh();
    }
  }

  /// Returns an error message, or null when the confirmation succeeded.
  Future<String?> _confirmSas() async {
    setState(() {
      _isConfirming = true;
    });
    try {
      await Hub.confirmSasVerification();
      return null;
    } on HubException catch (error) {
      return error.message;
    } finally {
      if (mounted) {
        setState(() {
          _isConfirming = false;
        });
      }
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _showStatusErrorSnackBar(String message) {
    final now = DateTime.now();
    final lastShownAt = _lastStatusErrorAt;
    if (_lastStatusError == message &&
        lastShownAt != null &&
        now.difference(lastShownAt) < const Duration(seconds: 30)) {
      return;
    }

    _lastStatusError = message;
    _lastStatusErrorAt = now;
    _showSnackBar(message);
  }
}

class _BackupDialogContent extends StatelessWidget {
  final bool isLoading;
  final String? recoveryKey;
  final String? error;
  final String idleMessage;
  final String loadingMessage;
  final String successMessage;

  const _BackupDialogContent({
    required this.isLoading,
    required this.recoveryKey,
    required this.error,
    required this.idleMessage,
    required this.loadingMessage,
    required this.successMessage,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (isLoading) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            height: 20,
            width: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 12),
          Flexible(child: Text(loadingMessage)),
        ],
      );
    }

    if (recoveryKey != null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(successMessage),
          const SizedBox(height: 12),
          SelectableText(
            recoveryKey!,
            style: Theme.of(context).textTheme.bodyLarge,
          ),
        ],
      );
    }

    if (error != null) {
      return Text(error!, style: TextStyle(color: colorScheme.error));
    }

    return Text(idleMessage);
  }
}

class _BackupSection extends StatelessWidget {
  final RecoveryState recoveryState;
  final bool isEnabling;
  final bool isResetting;
  final VoidCallback onEnable;
  final VoidCallback onReset;

  const _BackupSection({
    required this.recoveryState,
    required this.isEnabling,
    required this.isResetting,
    required this.onEnable,
    required this.onReset,
  });

  @override
  Widget build(BuildContext context) {
    final backupEnabled = recoveryState == RecoveryState.enabled;
    final isBusy = isEnabling || isResetting;
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Backup', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            backupEnabled
                ? 'Backup is enabled for this account.'
                : 'Create a recovery key for new devices.',
          ),
          const SizedBox(height: 12),
          if (backupEnabled) ...[
            Row(
              children: [
                Icon(Icons.check_circle, color: colorScheme.primary),
                const SizedBox(width: 8),
                const Text('Backup enabled'),
              ],
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: isBusy ? null : onReset,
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
                  : const Text('Reset backup'),
            ),
          ] else
            FilledButton(
              onPressed: isBusy ? null : onEnable,
              child: isEnabling
                  ? const SizedBox(
                      height: 18,
                      width: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Enable backup'),
            ),
        ],
      ),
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
                    ? 'This device is verified'
                    : 'This device is unverified',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text('Recovery: ${_recoveryStateLabel(status.recoveryState)}'),
        ],
      ),
    );
  }

  String _recoveryStateLabel(RecoveryState state) {
    return switch (state) {
      RecoveryState.enabled => 'enabled',
      RecoveryState.disabled => 'disabled',
      RecoveryState.incomplete => 'incomplete',
      RecoveryState.unknown => 'unknown',
    };
  }
}

class _RecoveryKeySection extends StatelessWidget {
  final TextEditingController controller;
  final bool isLoading;
  final VoidCallback onSubmit;

  const _RecoveryKeySection({
    required this.controller,
    required this.isLoading,
    required this.onSubmit,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Verify with recovery key',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          const Text('Enter your recovery key to verify this device.'),
          const SizedBox(height: 12),
          TextField(
            controller: controller,
            enabled: !isLoading,
            decoration: const InputDecoration(labelText: 'Recovery key'),
            obscureText: true,
            maxLines: 1,
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: isLoading ? null : onSubmit,
            child: isLoading
                ? const SizedBox(
                    height: 18,
                    width: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('Verify'),
          ),
        ],
      ),
    );
  }
}

class _DeviceListSection extends StatelessWidget {
  final List<VerificationDevice> devices;
  final bool isStarting;
  final ValueChanged<String> onStart;

  const _DeviceListSection({
    required this.devices,
    required this.isStarting,
    required this.onStart,
  });

  @override
  Widget build(BuildContext context) {
    final otherDevices = devices
        .where((device) => !device.isCurrentDevice && !device.isVerified)
        .toList();

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Verify with emojis',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          const Text('Choose another device and compare the emojis.'),
          const SizedBox(height: 8),
          if (otherDevices.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('No unverified other devices found.'),
            )
          else
            for (final device in otherDevices)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.devices_other_outlined),
                title: Text(device.displayName ?? device.deviceId),
                subtitle: Text(device.deviceId),
                trailing: FilledButton.tonal(
                  onPressed: isStarting ? null : () => onStart(device.deviceId),
                  child: isStarting
                      ? const SizedBox(
                          height: 18,
                          width: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Start'),
                ),
              ),
        ],
      ),
    );
  }
}

class _SasSection extends StatelessWidget {
  final SasVerification sas;
  final bool isConfirming;
  final VoidCallback onOpen;

  const _SasSection({
    required this.sas,
    required this.isConfirming,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Emoji verification',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text('Device: ${sas.deviceId}'),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: isConfirming ? null : onOpen,
            child: isConfirming
                ? const SizedBox(
                    height: 18,
                    width: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('Compare emojis'),
          ),
        ],
      ),
    );
  }
}
