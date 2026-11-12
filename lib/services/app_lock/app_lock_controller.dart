import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';
import 'package:meteor/services/app_lock/boot_clock.dart';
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

  /// Tells the system that what the app draws now may be seen: it keeps a
  /// cover over the app from when it left until this. Until a frame built
  /// after this call is on the surface, that still holds what the app showed
  /// when it left. The engine takes a second frame only once the first one
  /// has gone to be drawn, so the cover stays for two. By then the app may
  /// have left and come back again, with a new cover this must not take off,
  /// so the one meant is the one there is at the call.
  Future<void> showContent() async {
    final covering = MeteorAppLock.covering;
    if (!MeteorAppLock.coversContent || covering == null) {
      return;
    }
    final binding = WidgetsBinding.instance;
    await binding.endOfFrame;
    binding.scheduleFrame();
    await binding.endOfFrame;
    try {
      await MeteorAppLock.showContent(covering: covering);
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

  @override
  Future<void> showContent() async {}
}

/// How entering a PIN on the lock screen ended.
enum PinUnlockResult {
  unlocked,
  wrong,

  /// It was the last attempt, or a sign-out is owed already: no PIN is taken
  /// any more.
  attemptsExhausted,

  /// The attempt could not be counted on disk, so the PIN was not looked at.
  notCounted,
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
///
/// What is in memory is only a copy of the record on disk, which the share
/// extension changes too. Every change reads the record anew inside a
/// transaction of the store, and a wrong PIN is counted there before the PIN
/// is looked at, so that neither a second process nor a disk that takes no
/// writes hands out attempts.
class AppLockController extends ChangeNotifier {
  AppLockController({
    required this._store,
    this._system = const AppLockSystem(),
    Duration? Function()? clock,
    this._pinIterations = PinHash.defaultIterations,
  }) : _clock = clock ?? _defaultClock;

  static const pinLength = 4;
  static const maxAttempts = 3;
  static const gracePeriod = Duration(minutes: 2);

  /// PINs anyone would try first.
  static const forbiddenPins = {'0000', '1234'};

  /// Replaces the clock, for scenarios that run the whole app and cannot
  /// wait out [gracePeriod].
  @visibleForTesting
  static Duration? Function()? debugClock;

  static Duration? _defaultClock() => (debugClock ?? readBootClock)();

  static bool isPinAllowed(String pin) => !forbiddenPins.contains(pin);

  final AppLockStore _store;
  final AppLockSystem _system;

  /// Time since the device started, or null when that cannot be told.
  final Duration? Function() _clock;
  final int _pinIterations;
  final _random = Random.secure();

  AppLockRecord? _record;
  bool _isLocked = false;
  bool _countingFailed = false;
  BiometricKind? _biometricKind;
  AppLockSignOut _signOut = AppLockSignOut.none;
  bool _isAway = false;
  Duration? _leftAt;
  Future<void> Function()? _signOutEverywhere;
  bool _isDisposed = false;

  bool get isEnabled => _record != null;
  bool get isLocked => _isLocked;
  AppLockSignOut get signOut => _signOut;
  int get remainingAttempts =>
      max(0, maxAttempts - (_record?.failedAttempts ?? 0));
  int get failedAttempts => _record?.failedAttempts ?? 0;

  /// No PIN is taken any more and nothing unlocks: the accounts are to be
  /// signed out, after the last wrong PIN or because the user said so.
  bool get signOutOwed => _isOwed(_record);

  /// The last PIN was not looked at, because the attempt could not be
  /// counted on disk. The next one is looked at if it can be.
  bool get countingFailed => _countingFailed;

  /// What the device could unlock with, whether or not the user wants it to.
  BiometricKind? get biometricKind => _biometricKind;
  bool get biometricsEnabled => _record?.biometrics ?? false;

  /// Whether the lock screen offers the fingerprint or face.
  bool get canUnlockWithBiometrics =>
      _isLocked && biometricsEnabled && _biometricKind != null && !signOutOwed;

  /// Whether this process can sign the accounts out. The share extension
  /// cannot, and leaves that to the app.
  bool get canSignOut => _signOutEverywhere != null;

  static bool _isOwed(AppLockRecord? record) =>
      record != null &&
      (record.signOutPending || record.failedAttempts >= maxAttempts);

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
      case AppLifecycleState.hidden ||
          AppLifecycleState.paused ||
          AppLifecycleState.detached:
        if (!_isAway) {
          _isAway = true;
          _leftAt = _clock();
        }
      // Losing focus, a system dialog or the fingerprint prompt make the app
      // inactive while it is still on screen, which is not being away. Coming
      // back, it is on screen again from here on, focused or not.
      case AppLifecycleState.inactive:
        if (_isAway) {
          _comeBack();
        }
      case AppLifecycleState.resumed:
        _comeBack();
    }
  }

  void _comeBack() {
    final wasAway = _isAway;
    final leftAt = _leftAt;
    _isAway = false;
    _leftAt = null;
    if (!isEnabled) {
      return;
    }
    if (wasAway) {
      final now = _clock();
      // Without two readings there is nothing to compare, and one that went
      // backwards is no measure of anything.
      final wasBriefly =
          leftAt != null &&
          now != null &&
          now >= leftAt &&
          now - leftAt < gracePeriod;
      if (!_isLocked && !wasBriefly) {
        _isLocked = true;
        notifyListeners();
      }
      unawaited(refreshBiometricKind());
      unawaited(_adoptFromDisk());
    }
    // Only now that it is decided what the next frame shows.
    unawaited(_system.showContent());
  }

  /// Checks [pin] and unlocks, or counts a failed attempt. The attempt is
  /// counted on disk before the PIN is looked at, and taken back when the PIN
  /// was right.
  Future<PinUnlockResult> unlockWithPin(String pin) async {
    if (_record == null || !_isLocked) {
      return PinUnlockResult.unlocked;
    }
    return _checkPin(pin, unlocks: true);
  }

  /// Checks [pin] in an app that is open, before the lock is turned off or
  /// its PIN replaced: [PinUnlockResult.unlocked] says it was right. A wrong
  /// one counts as it does on the lock screen, and the last one locks the app
  /// and signs every account out.
  Future<PinUnlockResult> confirmPin(String pin) async {
    if (_record == null) {
      return PinUnlockResult.unlocked;
    }
    return _checkPin(pin, unlocks: false);
  }

  Future<PinUnlockResult> _checkPin(String pin, {required bool unlocks}) async {
    final PinUnlockResult result;
    try {
      result = await _store.transaction((transaction) async {
        final record = transaction.record;
        _record = record;
        if (record == null) {
          return PinUnlockResult.unlocked;
        }
        if (_isOwed(record)) {
          return PinUnlockResult.attemptsExhausted;
        }
        final counted = record.copyWith(
          failedAttempts: record.failedAttempts + 1,
        );
        try {
          await transaction.write(counted);
        } on FileSystemException catch (error) {
          debugPrint('AppLockController: counting the attempt failed: $error');
          return PinUnlockResult.notCounted;
        }
        _record = counted;
        if (await record.pin.matches(pin)) {
          final cleared = record.copyWith(failedAttempts: 0);
          await _writeIfPossible(transaction, cleared);
          _record = transaction.record;
          return PinUnlockResult.unlocked;
        }
        if (!_isOwed(counted)) {
          return PinUnlockResult.wrong;
        }
        // The count alone says as much; this only says it plainly.
        await _writeIfPossible(
          transaction,
          counted.copyWith(signOutPending: true),
        );
        _record = transaction.record;
        return PinUnlockResult.attemptsExhausted;
      });
    } on FileSystemException catch (error) {
      debugPrint('AppLockController: the lock record is out of reach: $error');
      _countingFailed = true;
      notifyListeners();
      return PinUnlockResult.notCounted;
    }
    _countingFailed = result == PinUnlockResult.notCounted;
    if (_record == null) {
      _forget();
      return PinUnlockResult.unlocked;
    }
    switch (result) {
      case PinUnlockResult.unlocked:
        if (unlocks) {
          _isLocked = false;
        }
      case PinUnlockResult.attemptsExhausted:
        _isLocked = true;
        unawaited(resumeSignOut());
      case PinUnlockResult.wrong || PinUnlockResult.notCounted:
        break;
    }
    notifyListeners();
    return result;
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
        await _unlockAfterBiometrics();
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
    final hash = await PinHash.of(pin, salt: salt, iterations: _pinIterations);
    _record = await _store.transaction((transaction) async {
      await transaction.write(
        AppLockRecord(
          pin: hash,
          biometrics: transaction.record?.biometrics ?? false,
        ),
      );
      return transaction.record;
    });
    notifyListeners();
    unawaited(_system.hideFromAppSwitcher(true));
    unawaited(refreshBiometricKind());
  }

  /// Turns the lock off. Throws a [FileSystemException] when the record
  /// cannot be removed.
  Future<void> disable() async {
    await _store.transaction((transaction) => transaction.delete());
    _forget();
  }

  /// Lets the fingerprint or face unlock, once the system has recognized
  /// the user, or stops it. Returns how asking the system went. Throws a
  /// [FileSystemException] when the choice cannot be stored.
  Future<BiometricOutcome> setBiometricsEnabled(
    bool enabled, {
    required String reason,
    required String cancelLabel,
  }) async {
    if (_record == null) {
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
    final record = await _store.transaction((transaction) async {
      final record = transaction.record;
      if (record != null) {
        await transaction.write(record.copyWith(biometrics: enabled));
      }
      return transaction.record;
    });
    if (record == null) {
      _forget();
      return BiometricOutcome.unavailable;
    }
    _record = record;
    notifyListeners();
    return BiometricOutcome.success;
  }

  /// Signs every account out and turns the lock off: what follows the last
  /// wrong PIN, and the way out for someone who forgot theirs. That this is
  /// owed goes to disk before the first account is signed out, and from then
  /// on nothing unlocks, in this process or the next. A failure leaves the
  /// app locked with [signOut] at [AppLockSignOut.failed], to be tried again
  /// when the user says so.
  Future<void> signOutEverywhere() async {
    final signOutEverywhere = _signOutEverywhere;
    if (signOutEverywhere == null || _signOut == AppLockSignOut.running) {
      return;
    }
    _signOut = AppLockSignOut.running;
    notifyListeners();
    try {
      final owed = await _store.transaction((transaction) async {
        final record = transaction.record;
        if (record != null && !record.signOutPending) {
          await transaction.write(record.copyWith(signOutPending: true));
        }
        return transaction.record;
      });
      if (owed != null) {
        _record = owed;
        _isLocked = true;
        notifyListeners();
        await signOutEverywhere();
        await _store.transaction((transaction) => transaction.delete());
      }
    } on Object catch (error) {
      debugPrint('AppLockController: signing out failed: $error');
      _signOut = AppLockSignOut.failed;
      notifyListeners();
      return;
    }
    _signOut = AppLockSignOut.none;
    _forget();
  }

  /// Goes on with a sign-out that is owed and does not run: one that did not
  /// finish in the process before, or that the share extension's last wrong
  /// PIN left to the app.
  Future<void> resumeSignOut() async {
    if (signOutOwed && _signOut == AppLockSignOut.none) {
      await signOutEverywhere();
    }
  }

  /// The share extension asks for the PIN in a process of its own, and what
  /// it counted or the app changed meanwhile holds here too.
  Future<void> _adoptFromDisk() async {
    final AppLockRecord? onDisk;
    try {
      onDisk = await _store.transaction(
        (transaction) async => transaction.record,
      );
    } on FileSystemException catch (error) {
      debugPrint('AppLockController: the lock record is out of reach: $error');
      return;
    }
    if (onDisk == null) {
      if (_record != null) {
        _forget();
      }
      return;
    }
    _record = onDisk;
    if (signOutOwed) {
      _isLocked = true;
    }
    notifyListeners();
    await resumeSignOut();
  }

  Future<void> _unlockAfterBiometrics() async {
    try {
      _record = await _store.transaction((transaction) async {
        final record = transaction.record;
        if (record != null && !_isOwed(record) && record.failedAttempts != 0) {
          await _writeIfPossible(
            transaction,
            record.copyWith(failedAttempts: 0),
          );
        }
        return transaction.record;
      });
    } on FileSystemException catch (error) {
      debugPrint('AppLockController: the lock record is out of reach: $error');
      return;
    }
    if (_record == null) {
      _forget();
    } else if (!signOutOwed) {
      _isLocked = false;
      notifyListeners();
    } else {
      notifyListeners();
      await resumeSignOut();
    }
  }

  /// For writes that only take a count back or repeat what the record says
  /// already: without them the record on disk is the stricter one.
  static Future<void> _writeIfPossible(
    AppLockTransaction transaction,
    AppLockRecord record,
  ) async {
    try {
      await transaction.write(record);
    } on FileSystemException catch (error) {
      debugPrint('AppLockController: saving the lock failed: $error');
    }
  }

  void _forget() {
    _record = null;
    _isLocked = false;
    _countingFailed = false;
    notifyListeners();
    unawaited(_system.hideFromAppSwitcher(false));
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }

  /// What waits for the record on disk may come back after the last listener
  /// has gone.
  @override
  void notifyListeners() {
    if (!_isDisposed) {
      super.notifyListeners();
    }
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
