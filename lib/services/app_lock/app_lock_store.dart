import 'dart:async';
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
    this.signOutPending = false,
  });

  final PinHash pin;

  /// Wrong PINs in a row. Kept on disk so that restarting the app does not
  /// hand out new attempts.
  final int failedAttempts;

  /// Whether a fingerprint or face may unlock instead of the PIN.
  final bool biometrics;

  /// Every account is to be signed out, and nothing unlocks until they are.
  /// Kept on disk so that quitting in the middle does not call it off.
  final bool signOutPending;

  AppLockRecord copyWith({
    int? failedAttempts,
    bool? biometrics,
    bool? signOutPending,
  }) => AppLockRecord(
    pin: pin,
    failedAttempts: failedAttempts ?? this.failedAttempts,
    biometrics: biometrics ?? this.biometrics,
    signOutPending: signOutPending ?? this.signOutPending,
  );
}

/// The record as it is while an [AppLockStore.transaction] holds it, and the
/// only way to change it.
abstract interface class AppLockTransaction {
  /// Null while the lock is off.
  AppLockRecord? get record;

  /// Throws a [FileSystemException] when the record cannot be stored.
  Future<void> write(AppLockRecord record);

  /// Throws a [FileSystemException] when the record cannot be removed.
  Future<void> delete();
}

/// Reads and writes `app_lock.json` in the app's data directory. The lock is
/// on exactly while the file exists. It is not part of `settings.json`,
/// because it belongs to the device and must not travel with the settings.
///
/// The app and its share extension are two processes with one record, and
/// each counts wrong PINs. Whatever reads the record to change it does so in
/// a [transaction], so that neither writes over what the other just wrote.
class AppLockStore {
  AppLockStore(String dataDir)
    : _file = File('$dataDir${Platform.pathSeparator}$fileName'),
      _lockFile = File('$dataDir${Platform.pathSeparator}$lockFileName');

  static const fileName = 'app_lock.json';
  static const lockFileName = 'app_lock.lock';
  static const _version = 1;

  /// The system's file locks do not keep two holders in one process apart,
  /// so those wait for each other here, by lock file.
  static final _lastInProcess = <String, Future<void>>{};

  final File _file;
  final File _lockFile;

  /// Runs [body] with the record as it is now, while no other transaction on
  /// this data directory runs, in this process or another: it waits for
  /// those, however long they take. Throws a [FileSystemException] only when
  /// the lock file itself cannot be opened or locked.
  Future<T> transaction<T>(
    Future<T> Function(AppLockTransaction transaction) body,
  ) async {
    final path = _lockFile.path;
    final before = _lastInProcess[path];
    final done = Completer<void>();
    _lastInProcess[path] = done.future;
    try {
      await before;
      final lock = await _lockFile.open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.blockingExclusive);
        return await body(_FileTransaction(this, await read()));
      } finally {
        // Closing gives the lock back.
        await lock.close();
      }
    } finally {
      if (identical(_lastInProcess[path], done.future)) {
        _lastInProcess.remove(path);
      }
      done.complete();
    }
  }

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

  Future<void> _write(AppLockRecord record) => writeFileAtomically(
    _file,
    jsonEncode({
      'version': _version,
      'salt': base64Encode(record.pin.salt),
      'iterations': record.pin.iterations,
      'hash': base64Encode(record.pin.hash),
      'failedAttempts': record.failedAttempts,
      'biometrics': record.biometrics,
      'signOutPending': record.signOutPending,
    }),
  );

  Future<void> _delete() async {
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
          'signOutPending': final bool signOutPending,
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
        signOutPending: signOutPending,
      );
    }
    throw const FormatException('Not an app lock record');
  }
}

class _FileTransaction implements AppLockTransaction {
  _FileTransaction(this._store, this._record);

  final AppLockStore _store;
  AppLockRecord? _record;

  @override
  AppLockRecord? get record => _record;

  @override
  Future<void> write(AppLockRecord record) async {
    await _store._write(record);
    _record = record;
  }

  @override
  Future<void> delete() async {
    await _store._delete();
    _record = null;
  }
}
