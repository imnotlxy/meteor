# Building an Android release

Release (and profile) builds compile the Dart code ahead of time with the engine's `gen_snapshot`. For Android targets, Flutter ships that tool only as a Linux x86-64 binary and a macOS universal binary (arm64 and x86-64). Build release APKs and app bundles on macOS, Apple Silicon included, or on x86-64 Linux. On arm64 Linux only debug builds work, since they run Dart in the JIT and need no `gen_snapshot`.

## Prerequisites

Besides Flutter and rustup:

- The Android SDK with the NDK version Flutter's Gradle plugin asks for (`flutter.ndkVersion`, currently 28.2.13676358). Gradle installs the SDK platform and CMake it needs on the first build.
- The Rust standard library for each ABI you build (see [Building](building.md#rust)).

```sh
sdkmanager --install "ndk;28.2.13676358"
rustup target add aarch64-linux-android
```

## Upload key

Meteor uses Play App Signing: Google holds the app signing key, and release builds are signed with the upload key. Neither the keystore nor its passwords belong in the checkout. Keep them outside, in a properties file next to the keystore:

```properties
storeFile=meteor-upload.jks
storePassword=...
keyAlias=...
keyPassword=...
```

A relative `storeFile` is resolved against the directory of the properties file. Point the build at the file with the environment variable `METEOR_UPLOAD_PROPERTIES`, or with the Gradle property `meteorUploadProperties` (`-PmeteorUploadProperties=<path>` on `flutter build`).

The build checks that the key's certificate is the upload certificate Play knows, whose SHA-256 is in `android/app/build.gradle.kts`. A release build without the file, or with a file that lacks any of the four entries, names a keystore that does not exist or does not open with `storePassword`, or names another key, fails and says why; it never falls back to the debug key. For a release APK of your own, e.g. `flutter run --release` on your phone, `-PmeteorDebugSignedRelease=true` (or `METEOR_DEBUG_SIGNED_RELEASE=true`) signs it with the debug key instead, but only when no properties file is named. App bundles only go to Play and always need the upload key. Debug and profile builds are signed with the debug key and need nothing.

## Build

Play Store builds are app bundles with Firebase Cloud Messaging (see [Push notifications](push.md)):

```sh
METEOR_UPLOAD_PROPERTIES=<path>/meteor-upload.properties just fcm-build appbundle
just fcm-off
```

`just fcm-build` and `just build` set `versionCode` to the commit count, from a clean checkout only (see [Build numbers](building.md#build-numbers)); `versionName` is the version in `pubspec.yaml`. App bundles carry `armeabi-v7a`, `arm64-v8a` and `x86_64` unless the arguments include `--target-platform`. Leave out `just fcm`/`fcm-build` for a build without Firebase, e.g. `just build apk --release --target-platform android-arm64`.

The bundle is at `build/app/outputs/bundle/release/app-release.aab`.
