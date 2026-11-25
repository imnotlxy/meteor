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

## Build

Play Store builds include Firebase Cloud Messaging (see [Push notifications](push.md)):

```sh
just fcm-build apk --release --target-platform android-arm64
just fcm-off
```

`just fcm-build` sets `versionCode` to the commit count, from a clean checkout only (see [Build numbers](building.md#build-numbers)). Leave out `just fcm`/`fcm-build` for a build without Firebase, e.g. `just build apk --release --target-platform android-arm64`. Drop `--target-platform` to build every ABI, or use `appbundle` instead of `apk` for the Play Store.

The release build type is still signed with the debug key.
