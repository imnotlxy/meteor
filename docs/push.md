# Push notifications

Meteor receives pushes while it is not running through Firebase Cloud Messaging (FCM) on Android, iOS and macOS. The committed tree does not depend on Firebase: the FCM transport is `packages/meteor_fcm`, outside the app's dependencies, and the app only knows the `PushProvider` interface (`packages/meteor_push`). Without FCM, notifications appear only while the app is running.

| Build | FCM |
| --- | --- |
| Android for the Play Store, iOS, macOS release | enable first |
| Windows, Linux, Flatpak | build as is |

Enable it with [just](https://github.com/casey/just) (or `tool/fcm.sh enable`), then build as usual:

```sh
just fcm                      # add meteor_fcm to the app
flutter build appbundle
just fcm-off                  # back to the build without Firebase
just fcm-build ipa --release  # enable and build in one step, numbered for the store
just fcm-off                  # back to the build without Firebase
```

- Enabling edits tracked files (`pubspec.yaml`, `pubspec.lock`, `lib/services/push/fcm_registration.dart`, the generated plugin registrants). Don't commit them; `just fcm-off` restores them. Both directions are idempotent and undo themselves if `flutter pub` fails.
- Don't build Windows with FCM enabled: `firebase_core`'s Windows plugin fails to link on ARM64.
- Builds with FCM are pinned: `packages/meteor_fcm/app.pubspec.lock` is the app's lockfile with FCM, and `packages/meteor_fcm/apple/Package.resolved` pins the Firebase Swift packages; enabling copies it into the Xcode workspaces.
- When `just fcm` warns that the recorded lockfile is stale, or after upgrading `firebase_core` or `firebase_messaging`, let Xcode resolve once with FCM enabled, run `just fcm-lock` and commit both files.
- Test the FCM package on its own: `cd packages/meteor_fcm && flutter analyze && flutter test`. Its `pubspec.lock` pins that; after `just fcm-lock`, copy `app.pubspec.lock` over it and run `flutter pub get` there to keep the two at the same versions.
