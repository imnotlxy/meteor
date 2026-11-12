# App lock

The lock belongs to the app, not to an account. It is on exactly when `app_lock.json` exists in the data directory (`AppLockStore`); the file holds the PIN as a salted PBKDF2-HMAC-SHA256 hash, the wrong attempts so far, whether biometrics may unlock, and whether a sign-out is still owed. A file that cannot be read locks the app with a PIN nothing matches, so the only way on is "Forgot PIN?".

`AppLockController` decides when the app is locked: on a cold start, and on coming back after `gracePeriod` away. `AppLockGate` sits in `MaterialApp.builder` and keeps everything below it out of sight, focus and hit testing while the lock screen shows; the pages stay mounted, and sync and notifications never learn of the lock. The share extension asks for the PIN on its own and cannot sign out.

After `maxAttempts` wrong PINs, or from "Forgot PIN?", `signOutEverywhere` signs every account out and removes the lock. The record remembers that this was owed, so a quit in the middle finishes on the next start.

Native parts are in `packages/meteor_app_lock`, over the channel `cc.lxy.meteor/app_lock`: the system's biometric prompt (Android `BiometricPrompt`, `LocalAuthentication` on iOS and macOS, Windows Hello; none on Linux) and keeping the window out of the app switcher (Android recents screenshots, a cover over the iOS scene).

Scenarios seed a lock with `launchApp(appLockPin:)` and move time with `MeteorApp.leaveFor`.
