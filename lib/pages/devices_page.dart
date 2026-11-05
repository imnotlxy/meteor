import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/device_info.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/request_generation.dart';
import 'package:meteor/services/sign_out.dart';
import 'package:meteor/theme/app_theme.dart';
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
  final Set<String> _finishedFlowIds = {};

  /// Resuming, finished verifications and device actions all reload, and an
  /// older list answering last would bring back a logged-out device.
  final RequestGeneration _deviceRequests = RequestGeneration();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _statusSubscription = HubEvents.verificationStatus.listen(_applyStatus);
    unawaited(_loadDevices());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statusSubscription.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Devices logged out on the server's account management page only show
    // up after coming back from the browser.
    if (state == AppLifecycleState.resumed) unawaited(_loadDevices());
  }

  Future<void> _loadDevices() async {
    final request = _deviceRequests.begin();
    try {
      final devices = await Hub.listDevices();
      if (!mounted || !request.isCurrent) return;
      setState(() {
        _devices = devices;
        _loadError = null;
      });
    } on HubException catch (error) {
      if (!mounted || !request.isCurrent) return;
      setState(() {
        _loadError = hubErrorMessage(
          context.l10n,
          context.l10n.devicesLoadFailed,
          error,
        );
      });
    }
  }

  /// A finished verification changes trust flags; reload to reflect them.
  void _applyStatus(VerificationStatus status) {
    if (!mounted) return;
    final newlyFinished = status.flows.where(
      (flow) =>
          flow.state == VerificationFlowState.done &&
          _finishedFlowIds.add(flow.flowId),
    );
    if (newlyFinished.isNotEmpty) unawaited(_loadDevices());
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
    final newName = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _RenameDeviceDialog(device: device),
    );
    if (!mounted) return;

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
        final retry = await _promptPassword(
          (password) =>
              Hub.deleteDevice(deviceId: device.deviceId, password: password),
        );
        if (retry == null || !mounted) return;
        await _handleDeleteOutcome(device, retry);
      case DeviceAccountManagementRequired(:final url):
        await _showAccountManagementDialog(url);
    }
  }

  Future<DeleteDeviceOutcome?> _promptPassword(
    Future<DeleteDeviceOutcome> Function(String password) submit,
  ) {
    return showDialog<DeleteDeviceOutcome>(
      context: context,
      builder: (dialogContext) => _PasswordPromptDialog(submit: submit),
    );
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

  /// The app-wide verification dialog takes over once the flow exists. A
  /// second request to the same device would make the SDK cancel both, so
  /// the device stays busy until the first one is out.
  Future<void> _verifyDevice(DeviceInfo device) async {
    final deviceId = device.deviceId;
    if (_busyDeviceIds.contains(deviceId)) return;
    setState(() => _busyDeviceIds.add(deviceId));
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
      _busyDeviceIds.remove(deviceId);
      if (mounted) setState(() {});
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}

/// Owns its controller so it outlives the route's exit animation, which
/// still builds the text field after the dialog's result is returned.
class _RenameDeviceDialog extends StatefulWidget {
  final DeviceInfo device;

  const _RenameDeviceDialog({required this.device});

  @override
  State<_RenameDeviceDialog> createState() => _RenameDeviceDialogState();
}

class _RenameDeviceDialogState extends State<_RenameDeviceDialog> {
  late final _controller = TextEditingController(
    text: widget.device.displayName ?? '',
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.devicesRenameTitle),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLines: 1,
        decoration: InputDecoration(
          labelText: l10n.devicesNameLabel,
          helperText: widget.device.deviceId,
        ),
        onSubmitted: (value) => Navigator.of(context).pop(value),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: Text(l10n.save),
        ),
      ],
    );
  }
}

/// Owns its controller for the same reason as [_RenameDeviceDialog]. The
/// password is sent from inside the dialog so that a rejected password or a
/// further step the server asks for shows up here instead of in a snackbar
/// that is hidden by default.
class _PasswordPromptDialog extends StatefulWidget {
  final Future<DeleteDeviceOutcome> Function(String password) submit;

  const _PasswordPromptDialog({required this.submit});

  @override
  State<_PasswordPromptDialog> createState() => _PasswordPromptDialogState();
}

class _PasswordPromptDialogState extends State<_PasswordPromptDialog> {
  final _controller = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final l10n = context.l10n;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final outcome = await widget.submit(_controller.text);
      if (mounted) Navigator.of(context).pop(outcome);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = error.code == HubErrorCode.incorrectPassword
            ? describeHubError(l10n, error)
            : hubErrorMessage(l10n, l10n.devicesLogOutFailed, error);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.devicesConfirmPasswordTitle),
      content: TextField(
        controller: _controller,
        autofocus: true,
        obscureText: true,
        maxLines: 1,
        enabled: !_submitting,
        decoration: InputDecoration(
          labelText: l10n.devicesPasswordLabel,
          errorText: _error,
          errorMaxLines: 3,
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: Text(l10n.devicesContinue),
        ),
      ],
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
    final subtitleLines = [
      // Unnamed devices already show their ID as the title.
      if (device.label != device.deviceId) device.deviceId,
      ?_activityLine(l10n, device),
    ];

    return ListTile(
      isThreeLine: subtitleLines.length > 1,
      leading: _VerificationIcon(device: device),
      title: Text(device.label, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: subtitleLines.isEmpty
          ? null
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final line in subtitleLines)
                  Text(line, maxLines: 1, overflow: TextOverflow.ellipsis),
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
            colorScheme.onSurfaceVariant,
            l10n.devicesNoEncryption,
          )
        : device.isVerified
        ? (
            Icons.verified_user,
            TrustColors.of(context).verified,
            l10n.devicesVerified,
          )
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

/// When the device was last active and from which IP address, so the user
/// can tell a suspicious session from their own.
String? _activityLine(AppLocalizations l10n, DeviceInfo device) {
  final activity = device.isCurrentDevice
      ? l10n.devicesActiveNow
      : _formatLastSeen(l10n, device.lastSeenAt);
  final ip = device.lastSeenIp?.trim();
  if (ip == null || ip.isEmpty) return activity;
  if (activity == null) return l10n.devicesSeenFromIp(ip);
  return l10n.devicesActivityFromIp(activity, ip);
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
