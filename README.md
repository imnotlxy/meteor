# Meteor

## Building the Rust library

The app's Rust code (`native/hub`) and the GStreamer plugin's (`packages/meteor_gstreamer/rust`) are built by Dart build hooks (`hook/build.dart` of each package, using `packages/meteor_cargo`) whenever Flutter builds the app: `flutter run` and `flutter build` invoke cargo themselves, and the libraries are bundled as native assets. Only [rustup](https://rustup.rs) (or another Rust toolchain on `PATH`) is needed, plus the standard library of every target the app is built for:

| Platform | Targets |
| --- | --- |
| Android | `aarch64-linux-android`, `armv7-linux-androideabi`, `x86_64-linux-android` (only the ABIs passed to `--target-platform`) |
| iOS | `aarch64-apple-ios`, and for the simulator `aarch64-apple-ios-sim` and `x86_64-apple-ios` |
| macOS | `aarch64-apple-darwin`, `x86_64-apple-darwin` |
| Linux | the host's target, installed with the toolchain |

```sh
rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
```

Targets are not installed automatically; a build missing one fails with the `rustup target add` command to run.

Flutter runs build hooks with only a few environment variables, such as `PATH` and `HOME`, so variables like `CARGO_HOME`, `PKG_CONFIG_PATH`, `PKG_CONFIG_LIBDIR` or `SCCACHE_*` exported in the shell do not reach cargo. Set them in the `[env]` table of a [Cargo configuration file](https://doc.rust-lang.org/cargo/reference/config.html) instead, e.g. `~/.cargo/config.toml` or a `.cargo/config.toml` in a directory above the checkout:

```toml
[build]
rustc-wrapper = "sccache"

[env]
# GStreamer development files outside the default pkg-config search path.
PKG_CONFIG_PATH = "/opt/gstreamer/lib/pkgconfig"
SCCACHE_DIR = "/var/cache/sccache"
```

The build hooks depend on every configuration file cargo reads, including ones that do not exist yet, so editing `[env]`, rustflags or the linker rebuilds the library on the next Flutter build. `[env]` only reaches the processes cargo starts, so cargo's own settings such as `CARGO_HOME` cannot be set this way; cargo then uses `$HOME/.cargo`.

## Building for iOS / macOS

The Apple Developer Team ID is not committed. Before opening the Xcode project, create a `Local.xcconfig` for each platform from the example file and fill in your own Team ID:

```sh
cp ios/Flutter/Local.xcconfig.example ios/Flutter/Local.xcconfig
cp macos/Runner/Configs/Local.xcconfig.example macos/Runner/Configs/Local.xcconfig
```

`Local.xcconfig` is git-ignored.

## Building the Flatpak

The manifest in `flatpak/` targets the GNOME 51 runtime (freedesktop 26.08). The build needs network access, since Flutter, pub and cargo download their dependencies while building.

Build and install for the current user with [just](https://github.com/casey/just), then run it:

```sh
just flatpak-install
flatpak run cc.lxy.meteor
```

`just flatpak` builds into `flatpak-build` without installing. Without just, run the `flatpak-builder` commands from the `justfile` directly, e.g.:

```sh
flatpak-builder --user --install-deps-from=flathub --force-clean --install flatpak-build flatpak/cc.lxy.meteor.yml
```

To produce a distributable bundle instead, export to a repo and run `flatpak build-bundle`:

```sh
flatpak-builder --user --install-deps-from=flathub --force-clean --repo=flatpak-repo flatpak-build flatpak/cc.lxy.meteor.yml
flatpak build-bundle flatpak-repo meteor.flatpak cc.lxy.meteor
```
