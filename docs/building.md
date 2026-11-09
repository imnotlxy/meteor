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

### One build for every tool

`cargo nextest`, the headless binary and the app's debug builds use the same profile and target directory, so a crate is built once for all of them as long as its features are the same. Keep it that way: settings for `[profile.test]` alone, or a `--target` for the host, would build every dependency a second time. Clippy checks crates separately, but only the workspace's own after the first run.

sccache shares dependencies between checkouts. The workspace's own crates miss it in another checkout, since their cache key holds the checkout's path, and so do proc macros, binaries and `cdylib`s, which it never caches.

Cargo and Flutter keep every variant they ever built. `just clean-stale` deletes what no build in this checkout used in the last 2 days (`--dry-run` lists it, `--keep-days` changes the age). It tells what builds use by when they last read its files, so it refuses to clean on a file system mounted `noatime`, and it refuses directories that are links or lead out of the checkout. It stops while cargo builds or an end-to-end run goes on in the checkout, and as Flutter holds no lock, it keeps Flutter's configurations while any other process works in the checkout.

## iOS and macOS

The Apple Developer Team ID is not committed. Before opening the Xcode projects, create a git-ignored `Local.xcconfig` for each platform and fill in your Team ID:

```sh
cp ios/Flutter/Local.xcconfig.example ios/Flutter/Local.xcconfig
cp macos/Runner/Configs/Local.xcconfig.example macos/Runner/Configs/Local.xcconfig
```

Release builds for the App Store and macOS need Firebase Cloud Messaging enabled first, see [Push notifications](push.md).
