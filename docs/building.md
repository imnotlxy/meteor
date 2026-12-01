# Building

## Rust

The Rust crates in `native/` (linked into `native/hub`) and the GStreamer plugin (`packages/meteor_gstreamer/rust`) and the macOS and Windows clipboard (`packages/meteor_files/rust`) are built by Dart build hooks (`hook/build.dart` of each package, using `packages/meteor_cargo`). `flutter run` and `flutter build` invoke cargo themselves and bundle the libraries as native assets.

You need [rustup](https://rustup.rs) (or another Rust toolchain on `PATH`) and the standard library of every target you build for:

| Platform | Targets |
| --- | --- |
| Android | `aarch64-linux-android`, `armv7-linux-androideabi`, `x86_64-linux-android` (only the ABIs passed to `--target-platform`) |
| iOS | `aarch64-apple-ios`; for the simulator `aarch64-apple-ios-sim` and `x86_64-apple-ios` |
| macOS | `aarch64-apple-darwin`, `x86_64-apple-darwin` |
| Linux, Windows | the host's target, installed with the toolchain |

```sh
rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
```

Targets are not installed automatically; a build missing one fails with the `rustup target add` command to run.

### Environment variables for cargo

Flutter runs build hooks with only a few environment variables, such as `PATH` and `HOME`, so `CARGO_HOME`, `PKG_CONFIG_PATH`, `PKG_CONFIG_LIBDIR`, `SCCACHE_*` and the like exported in the shell do not reach cargo. Set them in the `[env]` table of a [Cargo configuration file](https://doc.rust-lang.org/cargo/reference/config.html) instead, e.g. `~/.cargo/config.toml` or `.cargo/config.toml` in a directory above the checkout:

```toml
[build]
rustc-wrapper = "sccache"

[env]
# GStreamer development files outside the default pkg-config search path.
PKG_CONFIG_PATH = "/opt/gstreamer/lib/pkgconfig"
SCCACHE_DIR = "/var/cache/sccache"
```

A crates.io mirror goes into the same file, see [Building from mirrors](mirrors.md#cargo).

### One build for every tool

`cargo nextest`, the headless binary and the app's debug builds use the same profile and target directory, so a crate is built once for all of them as long as its features are the same. Keep it that way: settings for `[profile.test]` alone, or a `--target` for the host, would build every dependency a second time. Clippy checks crates separately, but only the workspace's own after the first run.

sccache shares dependencies between checkouts. The workspace's own crates miss it in another checkout, since their cache key holds the checkout's path, and so do proc macros, binaries and `cdylib`s, which it never caches.

Cargo and Flutter keep every variant they ever built. `just clean-stale` deletes what no build in this checkout used in the last 2 days (`--dry-run` lists it, `--keep-days` changes the age). It tells what builds use by when they last read its files, so it refuses to clean on a file system mounted `noatime`, and it refuses directories that are links or lead out of the checkout. It stops while cargo builds or an end-to-end run goes on in the checkout, and as Flutter holds no lock, it keeps Flutter's configurations while any other process works in the checkout.

## GStreamer on Windows

Windows has no GStreamer, so the hook of `packages/meteor_gstreamer` gets one: it downloads the official MSVC installer of the release pinned in `hook/src/windows_gstreamer.dart` (by SHA-256, for arm64 and x64), installs it in portable mode into `%LOCALAPPDATA%\meteor-build\gstreamer`, links the crate against it, and bundles the plugins listed there with the libraries they import next to `meteor.exe`. The first build downloads 300–550 MB; later builds and other checkouts reuse the installation. Nothing outside that directory changes, and a GStreamer installed on the machine is used neither by the build nor by the app.

The installation records the installer it came from and its files. A build that finds it empty, damaged or from another installer installs it again, and tells what it needs when it cannot download.

The Direct3D plugins offer the decoders the graphics hardware has, and GStreamer prefers them; everything else is decoded in software. To play another format, add its plugin to `bundledPlugins`; the libraries it needs follow by themselves. An import that is neither in the installation nor in `providedByWindows` fails the build, and so does a bundled file no entry of `hook/src/licenses.dart` claims: the licence texts and the source of every project in the app are written to `licenses\gstreamer` next to `meteor.exe` (`tool/windows_licenses.dart`, run when CMake installs the app), from what the build really bundled.

Cargo run by hand (`cargo nextest`, `cargo clippy`) does not go through the hook. Point it at the same installation, in the `[env]` table as above or in the shell, and put its `bin` on `PATH` to run the tests:

```toml
[env]
PKG_CONFIG = 'C:\Users\me\AppData\Local\meteor-build\gstreamer\gstreamer-1.0-msvc-arm64-1.28.8\bin\pkg-config.exe'
PKG_CONFIG_PATH = 'C:\Users\me\AppData\Local\meteor-build\gstreamer\gstreamer-1.0-msvc-arm64-1.28.8\lib\pkgconfig'
```

To move to another GStreamer release, change the version and both checksums.

## Localizations

The messages are in `lib/l10n/*.arb`. The Dart they are read through, `lib/l10n/app_localizations*.dart`, is generated and not committed. `flutter pub get`, `flutter run` and every `flutter build` write it, without the network. `flutter analyze` and `flutter test` do not, not even when they get the packages themselves, so run `flutter pub get` once in a new checkout, and `flutter gen-l10n` after changing a message. `just l10n` generates and also fails when a message lacks a translation.

The Chinese translation is in `app_zh.arb`: gen-l10n wants a file for the base language of every locale with a script, and `app_zh_Hans.arb`, the locale the app resolves to, inherits all of it.

## Build numbers

Builds for the stores are numbered by the commits up to `HEAD`: `just build apk`, `appbundle`, `ios`, `ipa` and `macos`, and `just fcm-build`, which enables Firebase first, pass the count `tool/build_number.sh` prints as `--build-number`, which becomes Android's `versionCode` and Apple's `CFBundleVersion`. Other targets, and builds run with `flutter build` directly, keep the number in `pubspec.yaml`.

The count only grows along main, so build what you upload from a clean checkout of main. The script refuses a tree with uncommitted changes, which would ship under the number of a commit without them; as enabling Firebase changes tracked files, run `just fcm-off` between two `just fcm-build`s. It also refuses a shallow clone (`git fetch --unshallow` first) and a copy without git.

## iOS and macOS

The Apple Developer Team ID is not committed. Before opening the Xcode projects, create a git-ignored `Local.xcconfig` for each platform and fill in your Team ID:

```sh
cp ios/Flutter/Local.xcconfig.example ios/Flutter/Local.xcconfig
cp macos/Runner/Configs/Local.xcconfig.example macos/Runner/Configs/Local.xcconfig
```

Release builds for the App Store and macOS need Firebase Cloud Messaging enabled first, see [Push notifications](push.md).

Build with `just build ipa`, `just build macos` or `just fcm-build`, which number builds as described in [Build numbers](#build-numbers); the extensions take the app's version and build number.

The Rust libraries are built for the deployment version Flutter gives build hooks, not for the Xcode projects' later one: Flutter writes that version into the `Info.plist` of the framework it wraps each library in, and App Store Connect rejects a framework built for a later system than its `Info.plist` states. After an iOS or macOS build, `just build` and `just fcm-build` run `dart tool/apple_minimum_versions.dart` (not `dart run`, which would run the build hooks for the host first). It fails when an extension or framework is built for a later system than its `Info.plist` states or lacks an architecture for the platform built for, and when any binary in the app, loose libraries, nested apps and XPC services included, needs a later system than the app; it also takes an `.app`, `.xcarchive` or `.ipa` to check.
