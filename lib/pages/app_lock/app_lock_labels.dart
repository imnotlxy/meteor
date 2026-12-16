import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';

/// What a way of unlocking is called.
String biometricName(AppLocalizations l10n, BiometricKind kind) =>
    switch (kind) {
      BiometricKind.biometrics => l10n.appLockBiometrics,
    };

IconData biometricIcon(BiometricKind kind) => switch (kind) {
  BiometricKind.biometrics => Icons.fingerprint,
};
