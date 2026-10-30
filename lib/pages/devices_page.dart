import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/device_info.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/sign_out.dart';
import 'package:meteor/widgets/sas_verification_dialog_content.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

enum _DeviceSort { name, lastSeen }

/// Lists every session of the account and lets the user verify (emoji SAS),
/// rename or log out each one.
class DevicesPage extends StatefulWidget {
  const DevicesPage({super.key});

  @override
  State<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends State<DevicesPage> with WidgetsBindingObserver {
  late final StreamSubscription<VerificationStatus> _statusSubscription;

  List<DeviceInfo>? _devices;
  String? _loadError;
  _DeviceSort _sort = _DeviceSort.name;
  final Set<String> _busyDeviceIds = {};
  final _activeSasNotifier = ValueNotifier<SasVerification?>(null);
  final _isStartingSasNotifier = ValueNotifier<bool>(false);
  SasVerificationState? _lastSasState;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _statusSubscription = HubEvents.verificationStatus.listen(_applyStatus);
    unawaited(_loadDevices());
    unawaited(_loadVerificationStatus());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statusSubscription.cancel();
    _activeSasNotifier.dispose();
    _isStartingSasNotifier.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Devices logged out on the server's account management page only show
    // up after coming back from the browser.
    if (state == AppLifecycleState.resumed) unawaited(_loadDevices());
  }

  Future<void> _loadDevices() async {
    try {
      final devices = await Hub.listDevices();
      if (!mounted) return;
      setState(() {
        _devices = devices;
        _loadError = null;
      });
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _loadError = hubErrorMessage(
          context.l10n,
          context.l10n.devicesLoadFailed,
          error,
        );
      });
    }
  }

  Future<void> _loadVerificationStatus() async {
    try {
      _applyStatus(await Hub.verificationStatus());
    } on HubException {
      // The device list is still useful without the SAS state.
    }
  }

  void _applyStatus(VerificationStatus status) {
    if (!mounted) return;
    _activeSasNotifier.value = status.activeSas;
    final sasState = status.activeSas?.state;
    // A finished verification changes trust flags; reload to reflect them.
    if (sasState != _lastSasState &&
        (sasState == SasVerificationState.done || sasState == null)) {
      unawaited(_loadDevices());
    }
    _lastSasState = sasState;
  }

  List<DeviceInfo> _sortedOtherDevices(List<DeviceInfo> devices) {
    final others = devices.where((device) => !device.isCurrentDevice).toList();
    switch (_sort) {
      case _DeviceSort.name:
        others.sort((a, b) {
          final byName = a.label.toLowerCase().compareTo(b.label.toLowerCase());
          return byName != 0 ? byName : a.deviceId.compareTo(b.deviceId);
        });
      case _DeviceSort.lastSeen:
        others.sort((a, b) {
          final aTime = a.lastSeenAt?.millisecondsSinceEpoch ?? 0;
          final bTime = b.lastSeenAt?.millisecondsSinceEpoch ?? 0;
          final byTime = bTime.compareTo(aTime);
          return byTime != 0 ? byTime : a.label.compareTo(b.label);
        });
    }
    return others;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.devicesTitle),
        actions: [
          PopupMenuButton<_DeviceSort>(
            tooltip: l10n.devicesSort,
            icon: const Icon(Icons.sort),
            initialValue: _sort,
            onSelected: (sort) => setState(() => _sort = sort),
            itemBuilder: (context) => [
              PopupMenuItem(
                value: _DeviceSort.name,
                child: Text(l10n.devicesSortByName),
              ),
              PopupMenuItem(
                value: _DeviceSort.lastSeen,
                child: Text(l10n.devicesSortByLastActive),
              ),
            ],
          ),
          IconButton(
            tooltip: l10n.devicesRefresh,
            onPressed: _loadDevices,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final devices = _devices;
    final loadError = _loadError;
    if (devices == null) {
      if (loadError != null) {
        return _ErrorView(message: loadError, onRetry: _loadDevices);
      }
      return const Center(child: CircularProgressIndicator());
    }

    final currentDevice = devices
        .where((device) => device.isCurrentDevice)
        .firstOrNull;
    final otherDevices = _sortedOtherDevices(devices);

    return RefreshIndicator(
      onRefresh: _loadDevices,
      child: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          ValueListenableBuilder<SasVerification?>(
            valueListenable: _activeSasNotifier,
            builder: (context, sas, _) => sas == null
                ? const SizedBox.shrink()
                : _ActiveSasBanner(
                    sas: sas,
                    onOpen: _showSasVerificationDialog,
                  ),
          ),
          if (currentDevice != null) ...[
            _SectionHeader(context.l10n.devicesThisDevice),
            _DeviceTile(
              device: currentDevice,
              isBusy: _busyDeviceIds.contains(currentDevice.deviceId),
              onVerify: null,
              onRename: () => _showRenameDialog(currentDevice),
              onLogout: _logoutCurrentDevice,
            ),
            const Divider(),
          ],
          _SectionHeader(
            otherDevices.isEmpty
                ? context.l10n.devicesNoOtherDevices
                : context.l10n.devicesOtherDevices,
          ),
          for (final device in otherDevices)
            _DeviceTile(
              device: device,
              isBusy: _busyDeviceIds.contains(device.deviceId),
              onVerify: device.hasEncryptionKeys && !device.isVerified
                  ? () => _verifyDevice(device)
                  : null,
              onRename: () => _showRenameDialog(device),
              onLogout: () => _logoutDevice(device),
            ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Future<void> _showRenameDialog(DeviceInfo device) async {
    final l10n = context.l10n;
    final controller = TextEditingController(text: device.displayName ?? '');
    final newName = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(context.l10n.devicesRenameTitle),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 1,
          decoration: InputDecoration(
            labelText: context.l10n.devicesNameLabel,
            helperText: device.deviceId,
          ),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: Text(context.l10n.save),
          ),
        ],
      ),
    );
    controller.dispose();

    final trimmed = newName?.trim();
    if (trimmed == null || trimmed == (device.displayName ?? '').trim()) {
      return;
    }
    await _runDeviceAction(device.deviceId, l10n.devicesRenameFailed, () async {
      await Hub.renameDevice(deviceId: device.deviceId, displayName: trimmed);
      _showSnackBar(l10n.devicesRenamed);
    });
  }

  Future<void> _logoutDevice(DeviceInfo device) async {
    final l10n = context.l10n;
    final confirmed = await _confirmLogout(
      title: l10n.devicesLogOutDeviceTitle,
      message: l10n.devicesLogOutDeviceMessage(device.label),
    );
    if (!confirmed) return;

    await _runDeviceAction(device.deviceId, l10n.devicesLogOutFailed, () async {
      final outcome = await Hub.deleteDevice(deviceId: device.deviceId);
      await _handleDeleteOutcome(device, outcome);
    });
  }

  Future<void> _handleDeleteOutcome(
    DeviceInfo device,
    DeleteDeviceOutcome outcome,
  ) async {
    switch (outcome) {
      case DeviceDeleted():
        if (mounted) _showSnackBar(context.l10n.devicesLoggedOut);
      case DevicePasswordRequired():
        final password = await _promptPassword();
        if (password == null || !mounted) return;
        final retry = await Hub.deleteDevice(
          deviceId: device.deviceId,
          password: password,
        );
        await _handleDeleteOutcome(device, retry);
      case DeviceAccountManagementRequired(:final url):
        await _showAccountManagementDialog(url);
    }
  }

  Future<String?> _promptPassword() {
    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(context.l10n.devicesConfirmPasswordTitle),
        content: TextField(
          controller: controller,
          autofocus: true,
          obscureText: true,
          maxLines: 1,
          decoration: InputDecoration(
            labelText: context.l10n.devicesPasswordLabel,
          ),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: Text(context.l10n.devicesContinue),
          ),
        ],
      ),
    ).whenComplete(controller.dispose);
  }

  Future<void> _showAccountManagementDialog(String? url) async {
    final l10n = context.l10n;
    final open = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(context.l10n.devicesManageOnlineTitle),
        content: Text(
          url == null
              ? context.l10n.devicesManageOnlineNoLinkMessage
              : context.l10n.devicesManageOnlineMessage,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(context.l10n.close),
          ),
          if (url != null)
            FilledButton.icon(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              icon: const Icon(Icons.open_in_new),
              label: Text(context.l10n.devicesOpen),
            ),
        ],
      ),
    );
    if (open != true || url == null) return;
    final launched = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    );
    if (!launched && mounted) {
      showErrorSnackBar(
        context,
        l10n.devicesOpenAccountManagementFailed,
        kind: ErrorVisibility.essential,
      );
    }
  }

  Future<void> _logoutCurrentDevice() async {
    final signOut = SignOutScope.of(context);
    final confirmed = await _confirmLogout(
      title: context.l10n.devicesLogOut,
      message: context.l10n.devicesLogOutCurrentMessage,
    );
    if (!confirmed) return;
    // Navigation on success is handled by main.dart via `HubEvents.loggedOut`.
    try {
      await signOut.signOut();
    } on HubException catch (error) {
      if (!mounted) return;
      showHubErrorSnackBar(
        context,
        context.l10n.settingsLogoutFailed,
        error,
        kind: ErrorVisibility.essential,
      );
    }
  }

  Future<bool> _confirmLogout({
    required String title,
    required String message,
  }) async {
    final colorScheme = Theme.of(context).colorScheme;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(context.l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              context.l10n.devicesLogOut,
              style: TextStyle(color: colorScheme.error),
            ),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  /// A failure stays quiet by default: the reloaded list still shows the
  /// device under its old name.
  Future<void> _runDeviceAction(
    String deviceId,
    String failureMessage,
    Future<void> Function() action,
  ) async {
    if (_busyDeviceIds.contains(deviceId)) return;
    setState(() => _busyDeviceIds.add(deviceId));
    try {
      await action();
    } on HubException catch (error) {
      if (mounted) {
        showHubErrorSnackBar(context, failureMessage, error);
      }
    } finally {
      if (mounted) {
        setState(() => _busyDeviceIds.remove(deviceId));
        unawaited(_loadDevices());
      }
    }
  }

  Future<void> _verifyDevice(DeviceInfo device) async {
    _isStartingSasNotifier.value = true;
    unawaited(_startSas(device.deviceId));
    await _showSasVerificationDialog();
  }

  Future<void> _startSas(String deviceId) async {
    try {
      await Hub.startSasVerification(deviceId);
    } on HubException catch (error) {
      if (mounted) {
        showHubErrorSnackBar(
          context,
          context.l10n.devicesStartVerificationFailed,
          error,
          kind: ErrorVisibility.essential,
        );
      }
    } finally {
      if (mounted) _isStartingSasNotifier.value = false;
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
        builder: (dialogContext) => _SasVerificationDialog(
          activeSas: _activeSasNotifier,
          isStarting: _isStartingSasNotifier,
          onDone: () {
            if (mounted) _showSnackBar(context.l10n.sasVerificationConfirmed);
          },
        ),
      );
    } finally {
      pollTimer.cancel();
      unawaited(_loadDevices());
      unawaited(_loadVerificationStatus());
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}

/// Emoji comparison dialog driven by the hub's `verification_status` events.
class _SasVerificationDialog extends StatefulWidget {
  final ValueListenable<SasVerification?> activeSas;
  final ValueListenable<bool> isStarting;
  final VoidCallback onDone;

  const _SasVerificationDialog({
    required this.activeSas,
    required this.isStarting,
    required this.onDone,
  });

  @override
  State<_SasVerificationDialog> createState() => _SasVerificationDialogState();
}

class _SasVerificationDialogState extends State<_SasVerificationDialog> {
  bool _isConfirming = false;
  bool _isWaitingForOtherDevice = false;
  bool _didFinish = false;
  bool _didSeeSas = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.activeSas.addListener(_handleSasChanged);
  }

  @override
  void dispose() {
    widget.activeSas.removeListener(_handleSasChanged);
    super.dispose();
  }

  void _handleSasChanged() {
    final sas = widget.activeSas.value;
    if (sas != null) _didSeeSas = true;
    final isDone = sas?.state == SasVerificationState.done;
    // main.dart shows the reason when the flow was cancelled.
    final isOver =
        isDone ||
        sas?.state == SasVerificationState.cancelled ||
        sas == null && _didSeeSas;
    if (!isOver || _didFinish) return;
    _didFinish = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      closeDialogRoute(context);
      if (isDone) widget.onDone();
    });
  }

  Future<void> _reportMismatch() async {
    try {
      await Hub.mismatchSasVerification();
    } on HubException catch (exception) {
      if (!mounted) return;
      setState(() => _error = describeHubError(context.l10n, exception));
    }
  }

  Future<void> _confirm() async {
    setState(() {
      _isConfirming = true;
      _error = null;
    });
    HubException? error;
    try {
      await Hub.confirmSasVerification();
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    setState(() {
      _isConfirming = false;
      _isWaitingForOtherDevice = error == null;
      _error = error == null ? null : describeHubError(context.l10n, error);
    });
    if (error == null) unawaited(Hub.pollSasVerification());
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: widget.isStarting,
      builder: (context, isStarting, _) => ValueListenableBuilder(
        valueListenable: widget.activeSas,
        builder: (context, sas, _) {
          final canCompare =
              sas?.state == SasVerificationState.readyToCompare &&
              sas?.emojis.isNotEmpty == true &&
              !_isWaitingForOtherDevice &&
              !_isConfirming;

          return AlertDialog(
            title: Text(context.l10n.sasCompareEmojis),
            content: SasVerificationDialogContent(
              sas: sas,
              error: _error,
              isStarting: isStarting,
              isWaitingForOtherDevice: _isWaitingForOtherDevice,
            ),
            actions: [
              TextButton(
                onPressed: () {
                  unawaited(Hub.cancelSasVerification());
                  Navigator.of(context).pop();
                },
                child: Text(context.l10n.cancel),
              ),
              TextButton(
                onPressed: canCompare ? _reportMismatch : null,
                child: Text(context.l10n.sasTheyDontMatch),
              ),
              FilledButton(
                onPressed: canCompare ? _confirm : null,
                child: _isConfirming
                    ? const SizedBox(
                        height: 18,
                        width: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(
                        _isWaitingForOtherDevice
                            ? context.l10n.sasWaiting
                            : context.l10n.sasTheyMatch,
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _ActiveSasBanner extends StatelessWidget {
  final SasVerification sas;
  final VoidCallback onOpen;

  const _ActiveSasBanner({required this.sas, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      color: colorScheme.primaryContainer,
      child: ListTile(
        leading: Icon(
          Icons.verified_user,
          color: colorScheme.onPrimaryContainer,
        ),
        title: Text(context.l10n.devicesSasInProgress),
        subtitle: Text(context.l10n.sasDevice(sas.deviceId)),
        trailing: FilledButton(
          onPressed: onOpen,
          child: Text(context.l10n.devicesSasCompare),
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader(this.title);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(
        title,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

enum _DeviceAction { rename, logout }

class _DeviceTile extends StatelessWidget {
  final DeviceInfo device;
  final bool isBusy;
  final VoidCallback? onVerify;
  final VoidCallback onRename;
  final VoidCallback onLogout;

  const _DeviceTile({
    required this.device,
    required this.isBusy,
    required this.onVerify,
    required this.onRename,
    required this.onLogout,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final activity = device.isCurrentDevice
        ? l10n.devicesActiveNow
        : _formatLastSeen(l10n, device.lastSeenAt);

    return ListTile(
      isThreeLine: activity != null,
      leading: _VerificationIcon(device: device),
      title: Text(device.label, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(device.deviceId, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (activity != null)
            Text(activity, maxLines: 1, overflow: TextOverflow.ellipsis),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isBusy)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else if (onVerify != null)
            FilledButton.tonal(
              onPressed: onVerify,
              child: Text(l10n.devicesVerify),
            ),
          PopupMenuButton<_DeviceAction>(
            enabled: !isBusy,
            tooltip: l10n.devicesOptions,
            onSelected: (action) => switch (action) {
              _DeviceAction.rename => onRename(),
              _DeviceAction.logout => onLogout(),
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                value: _DeviceAction.rename,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.edit_outlined),
                  title: Text(l10n.devicesRename),
                ),
              ),
              PopupMenuItem(
                value: _DeviceAction.logout,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.logout, color: colorScheme.error),
                  title: Text(
                    l10n.devicesLogOut,
                    style: TextStyle(color: colorScheme.error),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _VerificationIcon extends StatelessWidget {
  final DeviceInfo device;

  const _VerificationIcon({required this.device});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final (icon, color, tooltip) = !device.hasEncryptionKeys
        ? (
            Icons.no_encryption_outlined,
            colorScheme.outline,
            l10n.devicesNoEncryption,
          )
        : device.isVerified
        ? (Icons.verified_user, colorScheme.primary, l10n.devicesVerified)
        : (Icons.gpp_maybe_outlined, colorScheme.error, l10n.devicesUnverified);
    return Tooltip(
      message: tooltip,
      child: Icon(icon, color: color),
    );
  }
}

class _ErrorView extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const _ErrorView({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline_rounded, size: 44),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: Text(context.l10n.retry),
            ),
          ],
        ),
      ),
    );
  }
}

String? _formatLastSeen(AppLocalizations l10n, DateTime? time) {
  if (time == null) return null;
  final now = DateTime.now();
  final difference = now.difference(time);
  if (difference.inMinutes < 1) return l10n.devicesActiveJustNow;
  if (difference.inHours < 1) {
    return l10n.devicesActiveMinutesAgo(difference.inMinutes);
  }
  if (difference.inHours < 24) {
    return l10n.devicesActiveHoursAgo(difference.inHours);
  }
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(time.year, time.month, time.day);
  final days = today.difference(day).inDays;
  if (days == 1) return l10n.devicesActiveYesterday;
  if (days < 7) return l10n.devicesActiveDaysAgo(days);
  return l10n.devicesActiveOnDate(time);
}
