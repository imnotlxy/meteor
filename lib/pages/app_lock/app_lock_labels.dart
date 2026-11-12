import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';

/// What a way of unlocking is called, by its system's own name where it has
/// one. Those names are trademarks and stay untranslated.
String biometricName(AppLocalizations l10n, BiometricKind kind) =>
    switch (kind) {
      BiometricKind.biometrics => l10n.appLockBiometrics,
      BiometricKind.touchId => 'Touch ID',
      BiometricKind.faceId => 'Face ID',
      BiometricKind.opticId => 'Optic ID',
      BiometricKind.windowsHello => 'Windows Hello',
    };

IconData biometricIcon(BiometricKind kind) => switch (kind) {
  BiometricKind.faceId || BiometricKind.opticId => Icons.face_outlined,
  BiometricKind.biometrics ||
  BiometricKind.touchId ||
  BiometricKind.windowsHello => Icons.fingerprint,
};
