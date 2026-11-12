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
class MemoryAppLockStore implements AppLockStore {
  AppLockRecord? record;
  bool failsToWrite = false;

  @override
  Future<AppLockRecord?> read() async => record;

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

AppLockController createAppLock(
  String dataDir, {
  AppLockSystem? system,
  DateTime Function()? clock,
}) => createAppLockOn(AppLockStore(dataDir), system: system, clock: clock);

AppLockController createAppLockOn(
  AppLockStore store, {
  AppLockSystem? system,
  DateTime Function()? clock,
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
