# App lock

The lock belongs to the app, not to an account. It is on exactly when `app_lock.json` exists in the data directory (`AppLockStore`); the file holds the PIN as a salted PBKDF2-HMAC-SHA256 hash, the wrong attempts so far, whether biometrics may unlock, and whether a sign-out is still owed. A file that cannot be read locks the app with a PIN nothing matches, so the only way on is "Forgot PIN?".

`AppLockController` decides when the app is locked: on a cold start, and on coming back after `gracePeriod` away. `AppLockGate` sits in `MaterialApp.builder` and keeps everything below it out of sight, focus and hit testing while the lock screen shows; the pages stay mounted, and sync and notifications never learn of the lock.

Processes of the app share one record. Whatever changes it does so in `AppLockStore.transaction`, which holds an exclusive file lock on `app_lock.lock` beside the record (and a queue inside the process, since file locks do not keep two holders in one process apart). A PIN attempt is one transaction: read, count the attempt on disk, only then compare the PIN, and take the count back when it was right. A transaction waits for the lock as long as another holds it, without a timeout. Only storage that cannot be written to (the count, or the lock file itself) leaves the PIN unchecked (`PinUnlockResult.notCounted`), and the lock screen says that the device's storage could not be written to.

Turning the lock off and changing the PIN ask for the current PIN first (`CurrentPinPage`, `confirmPin`), and for the PIN only, never biometrics. That attempt is the same transaction with the same count, so the last wrong one locks the app and signs every account out, as on the lock screen.

After `maxAttempts` wrong PINs, or from "Forgot PIN?", `signOutEverywhere` writes `signOutPending` before it signs the first account out, and removes the record only after the last. While that is owed (`signOutOwed`) neither PIN nor biometrics unlock; the app goes on with it at the next start or return (`resumeSignOut`).

Time away is measured with `readBootClock` (`boot_clock.dart`), a clock that counts sleep and that setting the time does not move: `CLOCK_BOOTTIME`. It starts over with the device, and so does the process, which starts locked. Without two readings, or with a second one before the first, the app locks.

Native parts are in `packages/meteor_app_lock`, over the channel `cc.lxy.meteor/app_lock`: the system's biometric prompt (Android `BiometricPrompt`; none on Linux) and keeping the window out of the app switcher (Android recents screenshots, a cover over the Android activity). The cover goes up when the app leaves the screen and comes down only on `showContent`, which the controller sends after it decided whether to lock and two frames went out since (`AppLockSystem.showContent`). The app can leave and return again within those frames, so the plugin numbers every covering and tells Dart (`covered`), `showContent` carries the number there was when the app came back, and the plugin takes off only the covering that is still the latest.

Scenarios seed a lock with `launchApp(appLockPin:)` and move time with `MeteorApp.leaveFor`.

Besides `flutter test`, the Android part has a check of its own: `./gradlew :meteor_app_lock:testDebugUnitTest` in `android/` (`ContentCoverTest`).
