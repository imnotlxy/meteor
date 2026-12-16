# Building

## Rust

The Rust crates in `native/` (linked into `native/hub`) and the GStreamer plugin (`packages/meteor_gstreamer/rust`) are built by Dart build hooks (`hook/build.dart` of each package, using `packages/meteor_cargo`). `flutter run` and `flutter build` invoke cargo themselves and bundle the libraries as native assets.

You need [rustup](https://rustup.rs) (or another Rust toolchain on `PATH`) and the standard library of every target you build for:

| Platform | Targets |
| --- | --- |
| Android | `aarch64-linux-android`, `armv7-linux-androideabi`, `x86_64-linux-android` (only the ABIs passed to `--target-platform`) |
| Linux | the host's target, installed with the toolchain |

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

## Localizations

The messages are in `lib/l10n/*.arb`. The Dart they are read through, `lib/l10n/app_localizations*.dart`, is generated and not committed. `flutter pub get`, `flutter run` and every `flutter build` write it, without the network. `flutter analyze` and `flutter test` do not, not even when they get the packages themselves, so run `flutter pub get` once in a new checkout, and `flutter gen-l10n` after changing a message. `just l10n` generates and also fails when a message lacks a translation.

The Chinese translation is in `app_zh.arb`: gen-l10n wants a file for the base language of every locale with a script, and `app_zh_Hans.arb`, the locale the app resolves to, inherits all of it.

## Build numbers

Builds for the stores are numbered by the commits up to `HEAD`: `just build apk` and `appbundle` pass the count `tool/build_number.sh` prints as `--build-number`, which becomes Android's `versionCode`. Other targets, and builds run with `flutter build` directly, keep the number in `pubspec.yaml`.

The count only grows along main, so build what you upload from a clean checkout of main. The script refuses a tree with uncommitted changes, which would ship under the number of a commit without them. It also refuses a shallow clone (`git fetch --unshallow` first) and a copy without git.
