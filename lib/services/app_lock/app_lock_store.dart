import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meteor/services/app_lock/pin_hash.dart';
import 'package:meteor/services/atomic_file.dart';

/// What the app lock keeps while it is on.
class AppLockRecord {
  const AppLockRecord({
    required this.pin,
    this.failedAttempts = 0,
    this.biometrics = false,
  });

  final PinHash pin;

  /// Wrong PINs in a row. Kept on disk so that restarting the app does not
  /// hand out new attempts.
  final int failedAttempts;

  /// Whether a fingerprint or face may unlock instead of the PIN.
  final bool biometrics;

  AppLockRecord copyWith({int? failedAttempts, bool? biometrics}) =>
      AppLockRecord(
        pin: pin,
        failedAttempts: failedAttempts ?? this.failedAttempts,
        biometrics: biometrics ?? this.biometrics,
      );
}

/// Reads and writes `app_lock.json` in the app's data directory. The lock is
/// on exactly while the file exists. It is not part of `settings.json`,
/// because it belongs to the device and must not travel with the settings.
class AppLockStore {
  AppLockStore(String dataDir)
    : _file = File('$dataDir${Platform.pathSeparator}$fileName');

  static const fileName = 'app_lock.json';
  static const _version = 1;

  final File _file;

  /// Null while the lock is off. A file that cannot be read or understood
  /// gives a record no PIN matches, so that damaging it never opens the app.
  Future<AppLockRecord?> read() async {
    final String contents;
    try {
      contents = await _file.readAsString();
    } on PathNotFoundException {
      return null;
    } on FileSystemException {
      return AppLockRecord(pin: PinHash.unmatchable);
    }
    try {
      return _decode(jsonDecode(contents));
    } on FormatException {
      return AppLockRecord(pin: PinHash.unmatchable);
    }
  }

  Future<void> write(AppLockRecord record) => writeFileAtomically(
    _file,
    jsonEncode({
      'version': _version,
      'salt': base64Encode(record.pin.salt),
      'iterations': record.pin.iterations,
      'hash': base64Encode(record.pin.hash),
      'failedAttempts': record.failedAttempts,
      'biometrics': record.biometrics,
    }),
  );

  Future<void> delete() async {
    try {
      await _file.delete();
    } on PathNotFoundException {
      return;
    }
  }

  static AppLockRecord _decode(Object? json) {
    if (json
        case {
          'version': _version,
          'salt': final String salt,
          'iterations': final int iterations,
          'hash': final String hash,
          'failedAttempts': final int failedAttempts,
          'biometrics': final bool biometrics,
        }
        when iterations > 0 && failedAttempts >= 0) {
      return AppLockRecord(
        pin: PinHash(
          salt: Uint8List.fromList(base64Decode(salt)),
          iterations: iterations,
          hash: Uint8List.fromList(base64Decode(hash)),
        ),
        failedAttempts: failedAttempts,
        biometrics: biometrics,
      );
    }
    throw const FormatException('Not an app lock record');
  }
}
