import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';

/// The system side of the app lock, answering what the test says.
class FakeAppLockSystem extends AppLockSystem {
  BiometricKind? kind;
  BiometricOutcome outcome = BiometricOutcome.success;
  int prompts = 0;
  final hiddenFromSwitcher = <bool>[];
  int shownContent = 0;
  void Function()? onShowContent;

  @override
  Future<BiometricKind?> biometricKind() async => kind;

  @override
  Future<BiometricOutcome> authenticate({
    required String reason,
    required String cancelLabel,
  }) async {
    prompts++;
    return outcome;
  }

  @override
  Future<void> hideFromAppSwitcher(bool hidden) async =>
      hiddenFromSwitcher.add(hidden);

  @override
  Future<void> showContent() async {
    shownContent++;
    onShowContent?.call();
  }
}

/// A data directory of the test's own, gone when it ends.
String createAppLockDir() {
  final dir = Directory.systemTemp.createTempSync('meteor_app_lock_test');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir.path;
}

/// Few enough rounds that the hash runs without an isolate, which the fake
/// clock of a widget test would not see finish.
const testPinIterations = 2;

/// Keeps the record in memory, for widget tests, whose fake clock does not
/// see file work finish.
class MemoryAppLockStore implements AppLockStore, AppLockTransaction {
  @override
  AppLockRecord? record;
  bool failsToWrite = false;

  /// Null again whenever nothing runs: a finished future a test's setup left
  /// here would carry what waits for it out of the fake clock of the test.
  Future<void>? _last;

  @override
  Future<AppLockRecord?> read() async => record;

  @override
  Future<T> transaction<T>(
    Future<T> Function(AppLockTransaction transaction) body,
  ) {
    final before = _last;
    final result = before == null ? body(this) : before.then((_) => body(this));
    final done = result.then<void>((_) {}, onError: (_) {});
    _last = done;
    unawaited(
      done.whenComplete(() {
        if (identical(_last, done)) {
          _last = null;
        }
      }),
    );
    return result;
  }

  @override
  Future<void> write(AppLockRecord record) async {
    if (failsToWrite) {
      throw const FileSystemException('The disk is full');
    }
    this.record = record;
  }

  @override
  Future<void> delete() async => record = null;
}

String get _dart => [
  Platform.environment['FLUTTER_ROOT']!,
  'bin',
  'cache',
  'dart-sdk',
  'bin',
  Platform.isWindows ? 'dart.exe' : 'dart',
].join(Platform.pathSeparator);

List<String> _lockScript(String name, String dataDir) => [
  ['test', 'support', name].join(Platform.pathSeparator),
  '$dataDir${Platform.pathSeparator}${AppLockStore.lockFileName}',
];

/// Whether another process can take the lock an [AppLockStore.transaction]
/// on [dataDir] holds, asked of a process that tries once and does not wait.
Future<bool> canAnotherProcessLock(String dataDir) async {
  final result = await Process.run(
    _dart,
    _lockScript('try_file_lock.dart', dataDir),
  );
  return switch ((result.stdout as String).trim()) {
    'free' => true,
    'busy' => false,
    _ => throw StateError('try_file_lock: ${result.stdout}${result.stderr}'),
  };
}

/// Another process that holds the lock of [AppLockStore.transaction] on a
/// data directory, as the share extension does while it counts a PIN.
class OtherProcessLock {
  OtherProcessLock._(this._process, this._lines);

  final Process _process;
  final StreamIterator<String> _lines;

  static Future<OtherProcessLock> take(String dataDir) async {
    final process = await Process.start(
      _dart,
      _lockScript('hold_file_lock.dart', dataDir),
    );
    final holder = OtherProcessLock._(
      process,
      StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      ),
    );
    await holder._expect('held');
    return holder;
  }

  /// Ends once the holder has answered, which is a wait that whoever waits
  /// for the lock had every chance to give up in.
  Future<void> stillHolds() async {
    _process.stdin.writeln();
    await _process.stdin.flush();
    await _expect('still held');
  }

  Future<void> release() async {
    await _process.stdin.close();
    await _process.exitCode;
    await _lines.cancel();
  }

  Future<void> _expect(String line) async {
    if (!await _lines.moveNext() || _lines.current != line) {
      throw StateError('hold_file_lock did not say "$line"');
    }
  }
}

AppLockController createAppLock(
  String dataDir, {
  AppLockSystem? system,
  Duration? Function()? clock,
}) => createAppLockOn(AppLockStore(dataDir), system: system, clock: clock);

AppLockController createAppLockOn(
  AppLockStore store, {
  AppLockSystem? system,
  Duration? Function()? clock,
}) {
  final controller = AppLockController(
    store: store,
    system: system ?? FakeAppLockSystem(),
    clock: clock,
    pinIterations: testPinIterations,
  );
  addTearDown(controller.dispose);
  return controller;
}
