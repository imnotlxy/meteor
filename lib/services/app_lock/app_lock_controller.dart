import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';
import 'package:meteor/services/app_lock/pin_hash.dart';
import 'package:meteor_app_lock/meteor_app_lock.dart';

export 'package:meteor_app_lock/meteor_app_lock.dart'
    show BiometricKind, BiometricOutcome;

/// What the lock asks of the system. Answers "none" and "unavailable" where
/// the platform side is missing or fails, so the PIN always remains.
class AppLockSystem {
  const AppLockSystem();

  Future<BiometricKind?> biometricKind() async {
    try {
      return await MeteorAppLock.biometricKind();
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<BiometricOutcome> authenticate({
    required String reason,
    required String cancelLabel,
  }) async {
    try {
      return await MeteorAppLock.authenticate(
        reason: reason,
        cancelLabel: cancelLabel,
      );
    } on PlatformException {
      return BiometricOutcome.unavailable;
    } on MissingPluginException {
      return BiometricOutcome.unavailable;
    }
  }

  Future<void> hideFromAppSwitcher(bool hidden) async {
    try {
      await MeteorAppLock.hideFromAppSwitcher(hidden);
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }
}

/// For the share extension, whose lock only knows the PIN.
class PinOnlyAppLockSystem extends AppLockSystem {
  const PinOnlyAppLockSystem();

  @override
  Future<BiometricKind?> biometricKind() async => null;

  @override
  Future<BiometricOutcome> authenticate({
    required String reason,
    required String cancelLabel,
  }) async => BiometricOutcome.unavailable;

  @override
  Future<void> hideFromAppSwitcher(bool hidden) async {}
}

/// How entering a PIN on the lock screen ended.
enum PinUnlockResult {
  unlocked,
  wrong,

  /// It was the last attempt, and every account is being signed out.
  attemptsExhausted,
}

/// Where signing out of every account stands, which the lock does after the
/// last wrong PIN and when the user forgot theirs.
enum AppLockSignOut { none, running, failed }

/// The app lock: whether it is on, whether the app is locked right now, and
/// everything that changes either.
///
/// The lock belongs to the app, not to an account. It shuts on every start
/// and when the app returns after [gracePeriod] in the background; sync and
/// notifications go on behind it. The numbers are Element X's.
class AppLockController extends ChangeNotifier {
  AppLockController({
    required this._store,
    this._system = const AppLockSystem(),
    DateTime Function()? clock,
    this._pinIterations = PinHash.defaultIterations,
  }) : _clock = clock ?? _defaultClock;

  static const pinLength = 4;
  static const maxAttempts = 3;
  static const gracePeriod = Duration(minutes: 2);

  /// PINs anyone would try first.
  static const forbiddenPins = {'0000', '1234'};

  /// Replaces the wall clock, for scenarios that run the whole app and
  /// cannot wait out [gracePeriod].
  @visibleForTesting
  static DateTime Function()? debugClock;

  static DateTime _defaultClock() => (debugClock ?? DateTime.now)();

  static bool isPinAllowed(String pin) => !forbiddenPins.contains(pin);

  final AppLockStore _store;
  final AppLockSystem _system;

  /// The wall clock rather than a stopwatch, which stands still on some
  /// systems while the device sleeps.
  final DateTime Function() _clock;
  final int _pinIterations;
  final _random = Random.secure();

  AppLockRecord? _record;
  bool _isLocked = false;
  BiometricKind? _biometricKind;
  AppLockSignOut _signOut = AppLockSignOut.none;
  DateTime? _backgroundedAt;
  Future<void> Function()? _signOutEverywhere;

  bool get isEnabled => _record != null;
  bool get isLocked => _isLocked;
  AppLockSignOut get signOut => _signOut;
  int get remainingAttempts =>
      max(0, maxAttempts - (_record?.failedAttempts ?? 0));
  int get failedAttempts => _record?.failedAttempts ?? 0;

  /// No PIN is taken any more: the accounts are to be signed out.
  bool get attemptsExhausted => isEnabled && remainingAttempts == 0;

  /// What the device could unlock with, whether or not the user wants it to.
  BiometricKind? get biometricKind => _biometricKind;
  bool get biometricsEnabled => _record?.biometrics ?? false;

  /// Whether the lock screen offers the fingerprint or face.
  bool get canUnlockWithBiometrics =>
      _isLocked &&
      biometricsEnabled &&
      _biometricKind != null &&
      !attemptsExhausted;

  /// Whether this process can sign the accounts out. The share extension
  /// cannot, and leaves that to the app.
  bool get canSignOut => _signOutEverywhere != null;

  /// Call before the first frame: an app that is locked must not draw
  /// anything else first.
  Future<void> load() async {
    _record = await _store.read();
    _isLocked = _record != null;
    if (_record != null) {
      unawaited(_system.hideFromAppSwitcher(true));
      await refreshBiometricKind();
    }
  }

  /// How the lock signs every account out of this device.
  void attachSignOut(Future<void> Function() signOutEverywhere) {
    _signOutEverywhere = signOutEverywhere;
  }

  Future<void> refreshBiometricKind() async {
    final kind = await _system.biometricKind();
    if (kind != _biometricKind) {
      _biometricKind = kind;
      notifyListeners();
    }
  }

  void handleLifecycle(AppLifecycleState state) {
    switch (state) {
      // Losing focus, a system dialog or the fingerprint prompt make the app
      // inactive while it is still on screen, which is not being away.
      case AppLifecycleState.inactive:
        return;
      case AppLifecycleState.hidden ||
          AppLifecycleState.paused ||
          AppLifecycleState.detached:
        _backgroundedAt ??= _clock();
      case AppLifecycleState.resumed:
        final since = _backgroundedAt;
        _backgroundedAt = null;
        if (since == null || !isEnabled) {
          return;
        }
        unawaited(refreshBiometricKind());
        unawaited(_adoptAttemptsFromDisk());
        final away = _clock().difference(since);
        // A clock set back while the app was away must not keep it open.
        if (!_isLocked && (away >= gracePeriod || away.isNegative)) {
          _isLocked = true;
          notifyListeners();
        }
    }
  }

  /// Checks [pin] and unlocks, or counts a failed attempt. The count is on
  /// disk before the answer is.
  Future<PinUnlockResult> unlockWithPin(String pin) async {
    final record = _record;
    if (record == null || !_isLocked) {
      return PinUnlockResult.unlocked;
    }
    if (attemptsExhausted) {
      return PinUnlockResult.attemptsExhausted;
    }
    if (await record.pin.matches(pin)) {
      await _unlock();
      return PinUnlockResult.unlocked;
    }
    final failed = record.copyWith(failedAttempts: record.failedAttempts + 1);
    _record = failed;
    await _save(failed);
    notifyListeners();
    if (!attemptsExhausted) {
      return PinUnlockResult.wrong;
    }
    unawaited(signOutEverywhere());
    return PinUnlockResult.attemptsExhausted;
  }

  Future<BiometricOutcome> unlockWithBiometrics({
    required String reason,
    required String cancelLabel,
  }) async {
    if (!canUnlockWithBiometrics) {
      return BiometricOutcome.unavailable;
    }
    final outcome = await _system.authenticate(
      reason: reason,
      cancelLabel: cancelLabel,
    );
    switch (outcome) {
      case BiometricOutcome.success:
        if (canUnlockWithBiometrics) {
          await _unlock();
        }
      case BiometricOutcome.unavailable:
        await refreshBiometricKind();
      case BiometricOutcome.cancelled || BiometricOutcome.failed:
        break;
    }
    return outcome;
  }

  /// Turns the lock on with [pin], or replaces the PIN while it is on.
  /// Throws a [FileSystemException] when it cannot be stored.
  Future<void> setPin(String pin) async {
    assert(pin.length == pinLength && isPinAllowed(pin));
    final salt = Uint8List.fromList(
      List.generate(16, (_) => _random.nextInt(256)),
    );
    final record = AppLockRecord(
      pin: await PinHash.of(pin, salt: salt, iterations: _pinIterations),
      biometrics: biometricsEnabled,
    );
    await _store.write(record);
    _record = record;
    notifyListeners();
    unawaited(_system.hideFromAppSwitcher(true));
    unawaited(refreshBiometricKind());
  }

  /// Turns the lock off. Throws a [FileSystemException] when the record
  /// cannot be removed.
  Future<void> disable() async {
    await _store.delete();
    _forget();
  }

  /// Lets the fingerprint or face unlock, once the system has recognized
  /// the user, or stops it. Returns how asking the system went.
  Future<BiometricOutcome> setBiometricsEnabled(
    bool enabled, {
    required String reason,
    required String cancelLabel,
  }) async {
    final record = _record;
    if (record == null) {
      return BiometricOutcome.unavailable;
    }
    if (enabled) {
      final outcome = await _system.authenticate(
        reason: reason,
        cancelLabel: cancelLabel,
      );
      if (outcome != BiometricOutcome.success) {
        return outcome;
      }
    }
    final changed = (_record ?? record).copyWith(biometrics: enabled);
    await _store.write(changed);
    _record = changed;
    notifyListeners();
    return BiometricOutcome.success;
  }

  /// Signs every account out and turns the lock off: what follows the last
  /// wrong PIN, and the way out for someone who forgot theirs. A failure
  /// leaves the app locked with [signOut] at [AppLockSignOut.failed], to be
  /// tried again when the user says so.
  Future<void> signOutEverywhere() async {
    final signOutEverywhere = _signOutEverywhere;
    if (signOutEverywhere == null || _signOut == AppLockSignOut.running) {
      return;
    }
    _signOut = AppLockSignOut.running;
    notifyListeners();
    try {
      await signOutEverywhere();
      await _store.delete();
    } on Object catch (error) {
      debugPrint('AppLockController: signing out failed: $error');
      _signOut = AppLockSignOut.failed;
      notifyListeners();
      return;
    }
    _signOut = AppLockSignOut.none;
    _forget();
  }

  /// Goes on with a sign-out that the last wrong PIN started and that did
  /// not finish, in this process or in the one before.
  Future<void> resumeSignOut() async {
    if (attemptsExhausted && _signOut == AppLockSignOut.none) {
      await signOutEverywhere();
    }
  }

  /// The share extension asks for the PIN in a process of its own, and its
  /// wrong attempts count here too.
  Future<void> _adoptAttemptsFromDisk() async {
    final onDisk = await _store.read();
    final record = _record;
    if (onDisk == null ||
        record == null ||
        onDisk.failedAttempts <= record.failedAttempts) {
      return;
    }
    _record = record.copyWith(failedAttempts: onDisk.failedAttempts);
    if (attemptsExhausted) {
      _isLocked = true;
    }
    notifyListeners();
    await resumeSignOut();
  }

  Future<void> _unlock() async {
    final record = _record;
    _isLocked = false;
    if (record != null && record.failedAttempts != 0) {
      final cleared = record.copyWith(failedAttempts: 0);
      _record = cleared;
      await _save(cleared);
    }
    notifyListeners();
  }

  /// The count in memory holds for as long as the app runs even when the
  /// disk refuses it.
  Future<void> _save(AppLockRecord record) async {
    try {
      await _store.write(record);
    } on FileSystemException catch (error) {
      debugPrint('AppLockController: saving the lock failed: $error');
    }
  }

  void _forget() {
    _record = null;
    _isLocked = false;
    notifyListeners();
    unawaited(_system.hideFromAppSwitcher(false));
  }
}

/// Makes the app-wide [AppLockController] available below the app root, and
/// rebuilds its dependents when the lock changes.
class AppLockScope extends InheritedNotifier<AppLockController> {
  const AppLockScope({
    required AppLockController controller,
    required super.child,
    super.key,
  }) : super(notifier: controller);

  static AppLockController of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppLockScope>();
    assert(scope != null, 'AppLockScope was not found in the widget tree.');
    return scope!.notifier!;
  }
}
