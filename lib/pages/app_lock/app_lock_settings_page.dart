import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/app_lock_labels.dart';
import 'package:meteor/pages/app_lock/current_pin_page.dart';
import 'package:meteor/pages/app_lock/pin_setup_page.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/settings_group.dart';

/// Turns the app lock on and off, changes its PIN, and lets a fingerprint or
/// face unlock where the device has one enrolled.
///
/// Turning it off and changing the PIN ask for the current PIN first, so
/// that an app someone left open does not give its lock away.
class AppLockSettingsPage extends StatefulWidget {
  const AppLockSettingsPage({super.key});

  @override
  State<AppLockSettingsPage> createState() => _AppLockSettingsPageState();
}

class _AppLockSettingsPageState extends State<AppLockSettingsPage> {
  String? _error;
  bool _refreshedBiometrics = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_refreshedBiometrics) {
      _refreshedBiometrics = true;
      // A fingerprint may have been enrolled since the app started.
      AppLockScope.of(context).refreshBiometricKind();
    }
  }

  /// Whether the user entered the PIN the lock has now.
  Future<bool> _confirmCurrentPin(String title) async {
    final confirmed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => CurrentPinPage(title: title)),
    );
    return confirmed ?? false;
  }

  Future<void> _changePin() async {
    final title = context.l10n.appLockChangePin;
    if (await _confirmCurrentPin(title) && mounted) {
      await _choosePin(title);
    }
  }

  Future<void> _choosePin(String title) async {
    final controller = AppLockScope.of(context);
    final l10n = context.l10n;
    final pin = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => PinSetupPage(title: title)),
    );
    if (pin == null) {
      return;
    }
    await _save(l10n, () => controller.setPin(pin));
  }

  Future<void> _disable() async {
    final controller = AppLockScope.of(context);
    final l10n = context.l10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.appLockDisableTitle),
        constraints: const BoxConstraints(maxWidth: 560),
        content: Text(l10n.appLockDisableMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.appLockDisableConfirm),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    if (await _confirmCurrentPin(l10n.appLockDisable)) {
      await _save(l10n, controller.disable);
    }
  }

  Future<void> _setBiometrics(bool enabled, BiometricKind kind) async {
    final controller = AppLockScope.of(context);
    final l10n = context.l10n;
    await _save(l10n, () async {
      final outcome = await controller.setBiometricsEnabled(
        enabled,
        reason: l10n.appLockUnlockWith(biometricName(l10n, kind)),
        cancelLabel: l10n.cancel,
      );
      if (!mounted) {
        return;
      }
      if (outcome == BiometricOutcome.failed ||
          outcome == BiometricOutcome.unavailable) {
        setState(() {
          _error = l10n.appLockBiometricsFailed(biometricName(l10n, kind));
        });
      }
    });
  }

  Future<void> _save(
    AppLocalizations l10n,
    Future<void> Function() change,
  ) async {
    setState(() => _error = null);
    try {
      await change();
    } on FileSystemException {
      if (mounted) {
        setState(() => _error = l10n.appLockSaveFailed);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final controller = AppLockScope.of(context);
    final kind = controller.biometricKind;
    final error = _error;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.appLockTitle)),
      body: SettingsListView(
        children: [
          SettingsGroup(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.lock_outline),
                title: Text(l10n.appLockEnable),
                subtitle: Text(
                  l10n.appLockEnableDescription(
                    AppLockController.gracePeriod.inMinutes,
                  ),
                ),
                value: controller.isEnabled,
                onChanged: (enable) =>
                    enable ? _choosePin(l10n.appLockSetPin) : _disable(),
              ),
              if (controller.isEnabled)
                ListTile(
                  leading: const Icon(Icons.pin_outlined),
                  title: Text(l10n.appLockChangePin),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _changePin,
                ),
              if (controller.isEnabled && kind != null)
                SwitchListTile(
                  secondary: Icon(biometricIcon(kind)),
                  title: Text(
                    l10n.appLockUnlockWith(biometricName(l10n, kind)),
                  ),
                  value: controller.biometricsEnabled,
                  onChanged: (enabled) => _setBiometrics(enabled, kind),
                ),
            ],
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Semantics(liveRegion: true, child: InlineError(error)),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Text(
              l10n.appLockAttemptsNote(AppLockController.maxAttempts),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
