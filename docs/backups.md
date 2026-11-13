# Backups and device transfer

Meteor's data directory (`AppDataDirectory`, laid out in `native/meteor-matrix/src/accounts/layout.rs`) holds every account's access and refresh token, the crypto store with the device's private keys, the message database, the search index, the media caches, and the device's settings and app lock record. A copy of it on another device is a clone of the device: both would sync with the same tokens and decrypt with the same Olm account, and the server could not tell them apart. So none of it goes into the system's backups or moves to a new device.

| Platform | Rule | Where |
| --- | --- | --- |
| Android | `allowBackup="false"` leaves the app out of cloud and `adb` backups, and up to Android 11 out of device transfers. From Android 12 on, device transfers follow `data_extraction_rules.xml`, which excludes every domain from both cloud backups and device transfers. | `android/app/src/main/AndroidManifest.xml`, `res/xml/data_extraction_rules.xml` |
| iOS | The data directory in the App Group container (or Application Support) is flagged `isExcludedFromBackup` before anything is stored there, which keeps it out of iCloud and computer backups and so out of a device restored or set up from them. | `AppDataDirectory.prepare`, `darwin/Storage/BackupExclusion.swift` |
| macOS | The same flag also keeps the directory out of Time Machine, and so out of what Migration Assistant moves from a Time Machine backup. | as iOS |
| Windows | Nothing to do: the MSIX package's writes to `%APPDATA%` land in its own `LocalCache`, which roaming profiles and Windows Backup leave alone. | |
| Linux | Nothing to do: the Flatpak keeps the data in `~/.var/app/cc.lxy.meteor/data`, and nothing backs that up unless the user set up a backup of their home. | |

Temporary files (`getTemporaryDirectory`: recorded voice messages, notification avatars) are in directories none of the systems back up.

After a restore or transfer the app starts as a new install. Signing in makes a new device, which gets the message keys from the key backup or another session as after any new login. The old device keeps working, and can be signed out from the new one.

Run the checks of `BackupExclusion` on a Mac as the first lines of `darwin/Storage/checks/main.swift` say; `test/backups/backup_policy_test.dart` checks the rules of every platform's build.
