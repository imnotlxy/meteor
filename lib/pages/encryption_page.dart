import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// Lets the user verify this Matrix device through recovery or emoji SAS.
class EncryptionPage extends StatefulWidget {
  const EncryptionPage({super.key});

  @override
  State<EncryptionPage> createState() => _EncryptionPageState();
}

class _EncryptionPageState extends State<EncryptionPage> {
  final _recoveryKeyController = TextEditingController();
  late final StreamSubscription _statusSubscription;
  late final StreamSubscription _recoverSubscription;
  late final StreamSubscription _enableBackupSubscription;
  late final StreamSubscription _resetBackupSubscription;
  late final StreamSubscription _startSasSubscription;
  late final StreamSubscription _confirmSasSubscription;
  late final Timer _statusRefreshTimer;

  VerificationStatusResponse? _status;
  bool _isRecovering = false;
  bool _isEnablingBackup = false;
  bool _isResettingBackup = false;
  bool _isStartingSas = false;
  bool _isConfirming = false;
  final _activeSasNotifier = ValueNotifier<SasVerificationData?>(null);
  final _isStartingSasNotifier = ValueNotifier<bool>(false);
  Completer<EnableBackupResponse>? _enableBackupCompleter;
  Completer<ResetBackupResponse>? _resetBackupCompleter;
  Completer<ConfirmSasVerificationResponse>? _confirmSasCompleter;
  String? _lastStatusError;
  DateTime? _lastStatusErrorAt;

  @override
  void initState() {
    super.initState();
    _statusSubscription = VerificationStatusResponse.rustSignalStream.listen((
      signalPack,
    ) {
      if (!mounted) return;
      setState(() {
        _status = signalPack.message;
      });
      _activeSasNotifier.value = signalPack.message.activeSas;
      final error = signalPack.message.error;
      if (error != null) {
        _showStatusErrorSnackBar(error);
      }
    });
    _recoverSubscription = RecoverWithKeyResponse.rustSignalStream.listen((
      signalPack,
    ) {
      if (!mounted) return;
      setState(() {
        _isRecovering = false;
      });
      if (signalPack.message.success) {
        _recoveryKeyController.clear();
        _showSnackBar('Recovery key accepted');
      } else {
        _showSnackBar(signalPack.message.error ?? 'Recovery failed');
      }
    });
    _enableBackupSubscription = EnableBackupResponse.rustSignalStream.listen((
      signalPack,
    ) {
      if (!mounted) return;
      setState(() {
        _isEnablingBackup = false;
      });
      final completer = _enableBackupCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.complete(signalPack.message);
      } else if (!signalPack.message.success) {
        _showSnackBar(signalPack.message.error ?? 'Failed to enable backup');
      }
    });
    _resetBackupSubscription = ResetBackupResponse.rustSignalStream.listen((
      signalPack,
    ) {
      if (!mounted) return;
      setState(() {
        _isResettingBackup = false;
      });
      final completer = _resetBackupCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.complete(signalPack.message);
      } else if (!signalPack.message.success) {
        _showSnackBar(signalPack.message.error ?? 'Failed to reset backup');
      }
    });
    _startSasSubscription = StartSasVerificationResponse.rustSignalStream
        .listen((signalPack) {
          if (!mounted) return;
          setState(() {
            _isStartingSas = false;
          });
          _isStartingSasNotifier.value = false;
          if (!signalPack.message.success) {
            _showSnackBar(
              signalPack.message.error ?? 'Failed to start emoji verification',
            );
          } else {
            RequestVerificationStatus().sendSignalToRust();
          }
        });
    _confirmSasSubscription = ConfirmSasVerificationResponse.rustSignalStream
        .listen((signalPack) {
          if (!mounted) return;
          setState(() {
            _isConfirming = false;
          });
          if (signalPack.message.success) {
            final completer = _confirmSasCompleter;
            if (completer != null && !completer.isCompleted) {
              completer.complete(signalPack.message);
            } else {
              _showSnackBar('Emoji verification confirmed');
            }
          } else {
            final completer = _confirmSasCompleter;
            if (completer != null && !completer.isCompleted) {
              completer.complete(signalPack.message);
            } else {
              _showSnackBar(
                signalPack.message.error ?? 'Failed to confirm verification',
              );
            }
          }
        });

    _refresh();
    _statusRefreshTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!mounted) return;
      _refreshIfNeeded();
    });
  }

  @override
  void dispose() {
    _statusSubscription.cancel();
    _recoverSubscription.cancel();
    _enableBackupSubscription.cancel();
    _resetBackupSubscription.cancel();
    _startSasSubscription.cancel();
    _confirmSasSubscription.cancel();
    _statusRefreshTimer.cancel();
    _recoveryKeyController.dispose();
    _activeSasNotifier.dispose();
    _isStartingSasNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final needsVerification =
        status?.ownDeviceStatus != OwnDeviceVerificationStatusData.verified;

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
              padding: const EdgeInsets.all(16),
              children: [
                _StatusCard(status: status),
                const SizedBox(height: 16),
                _BackupCard(
                  recoveryState: status.recoveryState,
                  isEnabling: _isEnablingBackup,
                  isResetting: _isResettingBackup,
                  onEnable: _showEnableBackupDialog,
                  onReset: _showResetBackupDialog,
                ),
                const SizedBox(height: 16),
                if (needsVerification) ...[
                  _RecoveryKeyCard(
                    controller: _recoveryKeyController,
                    isLoading: _isRecovering,
                    onSubmit: _recoverWithKey,
                  ),
                  const SizedBox(height: 16),
                ],
                if (status.activeSas != null) ...[
                  _SasCard(
                    sas: status.activeSas!,
                    isConfirming: _isConfirming,
                    onOpen: _showSasVerificationDialog,
                  ),
                ] else
                  _DeviceListCard(
                    devices: status.devices,
                    isStarting: _isStartingSas,
                    onStart: _showSasVerificationDialogForDevice,
                  ),
              ],
            ),
    );
  }

  void _refresh() {
    RequestVerificationStatus().sendSignalToRust();
  }

  void _refreshIfNeeded() {
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    final status = _status;
    if (status == null ||
        status.activeSas != null ||
        _isStartingSas ||
        _isConfirming ||
        status.ownDeviceStatus != OwnDeviceVerificationStatusData.verified) {
      _refresh();
    }
  }

  void _recoverWithKey() {
    final recoveryKey = _recoveryKeyController.text.trim();
    if (recoveryKey.isEmpty) {
      _showSnackBar('Enter your recovery key');
      return;
    }

    setState(() {
      _isRecovering = true;
    });
    RecoverWithKeyRequest(recoveryKey: recoveryKey).sendSignalToRust();
  }

  Future<void> _showEnableBackupDialog() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        var isLoading = false;
        EnableBackupResponse? response;

        return StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('Enable backup'),
            content: _BackupDialogContent(
              isLoading: isLoading,
              recoveryKey: response?.recoveryKey,
              error: response?.success == false
                  ? response?.error ?? 'Failed to enable backup'
                  : null,
              idleMessage: 'Create a recovery key for this account.',
              loadingMessage: 'Generating encrypted backup...',
              successMessage:
                  'Save this recovery key now. It will not be shown again.',
            ),
            actions: [
              TextButton(
                onPressed: isLoading
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: Text(response?.success == true ? 'Close' : 'Cancel'),
              ),
              if (response?.recoveryKey != null)
                FilledButton.tonalIcon(
                  onPressed: () => _copyRecoveryKey(response!.recoveryKey!),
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
                            response = null;
                          });
                          final result = await _enableBackup();
                          if (!dialogContext.mounted) return;
                          setDialogState(() {
                            isLoading = false;
                            response = result;
                          });
                        },
                  child: const Text('Enable backup'),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<EnableBackupResponse> _enableBackup() {
    final completer = Completer<EnableBackupResponse>();
    _enableBackupCompleter = completer;
    setState(() {
      _isEnablingBackup = true;
    });
    EnableBackupRequest().sendSignalToRust();
    return completer.future.whenComplete(() {
      if (_enableBackupCompleter == completer) {
        _enableBackupCompleter = null;
      }
    });
  }

  Future<void> _showResetBackupDialog() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        var isLoading = false;
        ResetBackupResponse? response;

        return StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Text('Reset backup'),
            content: _BackupDialogContent(
              isLoading: isLoading,
              recoveryKey: response?.recoveryKey,
              error: response?.success == false
                  ? response?.error ?? 'Failed to reset backup'
                  : null,
              idleMessage:
                  'Replace your current backup and create a new recovery key.',
              loadingMessage: 'Resetting encrypted backup...',
              successMessage:
                  'Save this new recovery key now. It will not be shown again.',
            ),
            actions: [
              TextButton(
                onPressed: isLoading
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: Text(response?.success == true ? 'Close' : 'Cancel'),
              ),
              if (response?.recoveryKey != null)
                FilledButton.tonalIcon(
                  onPressed: () => _copyRecoveryKey(response!.recoveryKey!),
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
                            response = null;
                          });
                          final result = await _resetBackup();
                          if (!dialogContext.mounted) return;
                          setDialogState(() {
                            isLoading = false;
                            response = result;
                          });
                        },
                  style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(context).colorScheme.error,
                    foregroundColor: Theme.of(context).colorScheme.onError,
                  ),
                  child: const Text('Reset backup'),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<ResetBackupResponse> _resetBackup() {
    final completer = Completer<ResetBackupResponse>();
    _resetBackupCompleter = completer;
    setState(() {
      _isResettingBackup = true;
    });
    ResetBackupRequest().sendSignalToRust();
    return completer.future.whenComplete(() {
      if (_resetBackupCompleter == completer) {
        _resetBackupCompleter = null;
      }
    });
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
    StartSasVerificationRequest(deviceId: deviceId).sendSignalToRust();
    await _showSasVerificationDialog();
  }

  Future<void> _showSasVerificationDialog() async {
    PollSasVerificationRequest().sendSignalToRust();
    final pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      PollSasVerificationRequest().sendSignalToRust();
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
                  if (sas?.state == SasVerificationStateData.done &&
                      !didFinishVerification) {
                    didFinishVerification = true;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (!dialogContext.mounted) return;
                      Navigator.of(dialogContext).pop();
                      _showSnackBar('Emoji verification confirmed');
                    });
                  }
                  final canConfirm =
                      sas?.state == SasVerificationStateData.readyToCompare &&
                      sas?.emojis.isNotEmpty == true &&
                      !isWaitingForOtherDevice;

                  return AlertDialog(
                    title: const Text('Compare emojis'),
                    content: _SasDialogContent(
                      sas: sas,
                      error: error,
                      isStarting: isStarting,
                      isWaitingForOtherDevice: isWaitingForOtherDevice,
                    ),
                    actions: [
                      TextButton(
                        onPressed: () {
                          CancelSasVerificationRequest().sendSignalToRust();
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
                                final result = await _confirmSas();
                                if (!dialogContext.mounted) return;
                                if (result.success) {
                                  PollSasVerificationRequest()
                                      .sendSignalToRust();
                                  setDialogState(() {
                                    isConfirming = false;
                                    isWaitingForOtherDevice = true;
                                  });
                                  return;
                                }
                                setDialogState(() {
                                  isConfirming = false;
                                  error =
                                      result.error ??
                                      'Failed to confirm verification';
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
      RequestVerificationStatus().sendSignalToRust();
    }
  }

  Future<ConfirmSasVerificationResponse> _confirmSas() {
    final completer = Completer<ConfirmSasVerificationResponse>();
    _confirmSasCompleter = completer;
    setState(() {
      _isConfirming = true;
    });
    ConfirmSasVerificationRequest().sendSignalToRust();
    return completer.future.whenComplete(() {
      if (_confirmSasCompleter == completer) {
        _confirmSasCompleter = null;
      }
    });
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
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

class _BackupCard extends StatelessWidget {
  final RecoveryStateData recoveryState;
  final bool isEnabling;
  final bool isResetting;
  final VoidCallback onEnable;
  final VoidCallback onReset;

  const _BackupCard({
    required this.recoveryState,
    required this.isEnabling,
    required this.isResetting,
    required this.onEnable,
    required this.onReset,
  });

  @override
  Widget build(BuildContext context) {
    final backupEnabled = recoveryState == RecoveryStateData.enabled;
    final isBusy = isEnabling || isResetting;
    final colorScheme = Theme.of(context).colorScheme;

    return Card(
      child: Padding(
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
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  final VerificationStatusResponse status;

  const _StatusCard({required this.status});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final verified =
        status.ownDeviceStatus == OwnDeviceVerificationStatusData.verified;

    return Card(
      child: Padding(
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
      ),
    );
  }

  String _recoveryStateLabel(RecoveryStateData state) {
    return switch (state) {
      RecoveryStateData.enabled => 'enabled',
      RecoveryStateData.disabled => 'disabled',
      RecoveryStateData.incomplete => 'incomplete',
      RecoveryStateData.unknown => 'unknown',
    };
  }
}

class _RecoveryKeyCard extends StatelessWidget {
  final TextEditingController controller;
  final bool isLoading;
  final VoidCallback onSubmit;

  const _RecoveryKeyCard({
    required this.controller,
    required this.isLoading,
    required this.onSubmit,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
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
              decoration: const InputDecoration(
                labelText: 'Recovery key',
                border: OutlineInputBorder(),
              ),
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
      ),
    );
  }
}

class _DeviceListCard extends StatelessWidget {
  final List<VerificationDeviceData> devices;
  final bool isStarting;
  final ValueChanged<String> onStart;

  const _DeviceListCard({
    required this.devices,
    required this.isStarting,
    required this.onStart,
  });

  @override
  Widget build(BuildContext context) {
    final otherDevices = devices
        .where((device) => !device.isCurrentDevice && !device.isVerified)
        .toList();

    return Card(
      child: Padding(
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
                    onPressed: isStarting
                        ? null
                        : () => onStart(device.deviceId),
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
      ),
    );
  }
}

class _SasCard extends StatelessWidget {
  final SasVerificationData sas;
  final bool isConfirming;
  final VoidCallback onOpen;

  const _SasCard({
    required this.sas,
    required this.isConfirming,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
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
      ),
    );
  }
}

class _SasDialogContent extends StatelessWidget {
  final SasVerificationData? sas;
  final String? error;
  final bool isStarting;
  final bool isWaitingForOtherDevice;

  const _SasDialogContent({
    required this.sas,
    required this.error,
    required this.isStarting,
    required this.isWaitingForOtherDevice,
  });

  @override
  Widget build(BuildContext context) {
    final currentSas = sas;
    final colorScheme = Theme.of(context).colorScheme;

    if (currentSas == null) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isStarting) ...[
            const SizedBox(
              height: 20,
              width: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
          ],
          const Flexible(
            child: Text(
              'Accept the verification request on your other device.',
            ),
          ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Device: ${currentSas.deviceId}'),
        if (isWaitingForOtherDevice) ...[
          const SizedBox(height: 12),
          const Text('Waiting for the other device to confirm.'),
        ],
        if (error != null) ...[
          const SizedBox(height: 12),
          Text(error!, style: TextStyle(color: colorScheme.error)),
        ],
        const SizedBox(height: 12),
        if (currentSas.emojis.isEmpty)
          const Text('Accept the verification request on your other device.')
        else
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final emoji in currentSas.emojis)
                _EmojiChip(
                  symbol: emoji.symbol,
                  description: emoji.description,
                ),
            ],
          ),
      ],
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
