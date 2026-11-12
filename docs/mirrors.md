# Building from mirrors

Builds download from crates.io, pub.dev, GitHub, Google's storage and a few more hosts. Where those are slow or out of reach, each download can come from a mirror in one of two ways:

- the tool that downloads has a mirror setting of its own, and still checks what it gets against a lock file or a signature: [configure the tool](#tools-with-a-mirror-setting);
- it has none, or its setting gives the check up, but the repository pins the download by SHA-256: [`just prefetch`](#just-prefetch) downloads it from the mirror, checks it and puts it where the tool looks first.

Nothing here changes a build without mirrors, and no lock file changes by building from one. `https://mirror.example` stands for your mirror throughout. What neither way covers is [listed last](#not-covered).

## Tools with a mirror setting

| Download | Setting | A changed download is refused by |
| --- | --- | --- |
| Crates | `[source]` in `~/.cargo/config.toml` | cargo, by the checksums of `Cargo.lock`, with and without `--locked` |
| Git: the Flutter SDK, Flatpak's git sources, the sources of `just libwebrtc` | git `insteadOf` | git, by the pinned commit |
| Flatpak runtimes and SDK extensions | `flatpak remote-modify --url` | Flatpak, by Flathub's GPG signature |
| npm packages of the call tests | `npm_config_registry` | npm, by the `integrity` of `package-lock.json` |
| Rust toolchains and targets | `RUSTUP_DIST_SERVER` | **nobody**: the checksums come from the mirror too |
| Dart SDK, engine and fonts of a Flutter SDK outside Flatpak | `FLUTTER_STORAGE_BASE_URL` | **nobody** |
| Gradle plugins and Android libraries | a Gradle init script | **nobody**: the repository has no verification metadata |
| Container images of the call tests | `registries.conf` | **nobody**: images are named by tag |

Use the last four only with a mirror you trust as much as its origin.

### cargo

```toml
# ~/.cargo/config.toml
[source.crates-io]
replace-with = "mirror"

[source.mirror]
registry = "sparse+https://mirror.example/crates.io-index/"
```

It has to be a configuration file, `~/.cargo/config.toml` or `.cargo/config.toml` in a directory above the checkout: Flutter runs the build hooks that call cargo without `CARGO_HOME` and every other `CARGO_*` variable ([Building](building.md#environment-variables-for-cargo)), so `CARGO_SOURCE_*` and a configuration in another `CARGO_HOME` only reach cargo run by hand. `Cargo.lock` keeps naming crates.io.

### git

```sh
git config --global url."https://mirror.example/github.com/".insteadOf "https://github.com/"
```

`just libwebrtc` fetches inside a Flatpak sandbox, which does not see `~/.gitconfig`, but takes the same from the environment. It fetches pinned commits by their hash, from `github.com` and several `googlesource.com` hosts, so the mirror has to allow that:

```sh
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0=url.https://mirror.example/github.com/.insteadOf \
GIT_CONFIG_VALUE_0=https://github.com/ \
just libwebrtc
```

### Flathub

```sh
flatpak remote-modify --user --url=https://mirror.example/flathub flathub
```

### npm, rustup, Flutter

```sh
export npm_config_registry=https://mirror.example/npm/
export RUSTUP_DIST_SERVER=https://mirror.example/rustup
export RUSTUP_UPDATE_ROOT=https://mirror.example/rustup/rustup
export FLUTTER_STORAGE_BASE_URL=https://mirror.example/flutter
```

The Flatpak build does not use `FLUTTER_STORAGE_BASE_URL`: its Flutter artifacts are pinned and come through `just prefetch flatpak`.

### Gradle

```kotlin
// ~/.gradle/init.d/mirror.init.gradle.kts
val mirrors = mapOf(
    "https://repo.maven.apache.org/maven2" to "https://mirror.example/maven-central",
    "https://dl.google.com/dl/android/maven2" to "https://mirror.example/google",
    "https://plugins.gradle.org/m2" to "https://mirror.example/gradle-plugins",
    "https://jitpack.io" to "https://mirror.example/jitpack",
)

fun RepositoryHandler.useMirrors() = withType<MavenArtifactRepository>().configureEach {
    mirrors[url.toString().trimEnd('/')]?.let { setUrl(it) }
}

beforeSettings {
    pluginManagement.repositories.useMirrors()
    dependencyResolutionManagement.repositories.useMirrors()
}
allprojects {
    buildscript.repositories.useMirrors()
    repositories.useMirrors()
}
```

### Container images

```toml
# ~/.config/containers/registries.conf
[[registry]]
location = "docker.io"

[[registry.mirror]]
location = "mirror.example/docker.io"
```

and the same for `ghcr.io`.

## `just prefetch`

pub has a mirror setting, `PUB_HOSTED_URL`, but **do not build with it**: it rewrites the `url` of every package in `pubspec.lock`, so `--enforce-lockfile` fails, and without that flag pub accepts a package that differs from the lock file, warns, and writes the new checksum into the lock file. Other downloads have no setting at all. For these:

```sh
just prefetch            # what `flutter pub get` and `flutter build` download
just prefetch flatpak    # one or more of the groups below
```

| Group | Fetches, pinned in | Into |
| --- | --- | --- |
| `app` (the default) | the packages of `pubspec.lock` and of `packages/meteor_fcm/app.pubspec.lock` | the pub cache |
| | flutter_webrtc's prebuilt libwebrtc on Linux and Windows, `flatpak/generated-sources/libwebrtc.json` and `libwebrtc-windows.json` | the package in the pub cache |
| | the GStreamer installer on Windows, `packages/meteor_gstreamer/hook/src/windows_gstreamer.dart` | `%LOCALAPPDATA%\meteor-build\gstreamer` |
| `flutter` | the packages the Flutter SDK on `PATH` builds its tool from on its first run, its `pubspec.lock` | the pub cache |
| `flatpak` | the archives of `flatpak/generated-sources` for this machine: crates, packages, Flutter artifacts, libwebrtc | `.flatpak-builder/downloads` |
| `libwebrtc` | the LLVM of `tool/libwebrtc/sources.json` for every Linux target, as a build for another architecture needs both | `~/.cache/meteor-libwebrtc/downloads` |
| `libwebrtc-windows` | the LLVM for this machine and the Windows runtime libraries, from the same file | the same |
| `e2e` | continuwuity, `tool/e2e/homeservers/continuwuity.sh` | `~/.cache/meteor-e2e` |

Afterwards build as always: `flutter pub get` (also with `--enforce-lockfile`), `flutter build`, `just flatpak`, `just libwebrtc` and `just e2e` find these files and do not download them. Run it again after a lock file or a pin changes; what is in place is not fetched again. It needs Python 3.12 or newer; on Windows, run `python tool\prefetch.py`.

pub still asks pub.dev which versions exist, to tell of newer ones, and goes on without an answer. Where that takes long to fail, `flutter pub get --offline` and `flutter build --no-pub` do not ask.

The pins are the ones the builds already have, so there is nothing to keep in step. Every download is checked against its SHA-256 before it is put in place; one that differs is deleted and fails the run, and nothing is fetched from the origin instead. A mirror therefore needs no trust. A pin that would put a file outside the cache it belongs to fails the run before anything is fetched.

Git sources are not prefetched, as git `insteadOf` covers them: with it, `just flatpak-download` after `just prefetch flatpak` only clones.

### `mirrors.toml`

Without rules, everything comes from where it is pinned. Rules go into `~/.config/meteor-build/mirrors.toml` (`%APPDATA%\meteor-build\mirrors.toml` on Windows), or the file given with `--mirrors`:

```toml
[rewrite]
"https://pub.dev/api/archives/{name}-{version}.tar.gz" = "https://mirror.example/pub/packages/{name}/versions/{version}.tar.gz"
"https://static.crates.io/crates/{name}/{name}-{version}.crate" = "https://mirror.example/crates/{name}/{version}/download"
"https://storage.googleapis.com/" = "https://mirror.example/flutter/"
"https://github.com/" = "https://mirror.example/github.com/"
```

A rule replaces the start of a URL, like git's `insteadOf`, and the first rule that matches wins. For a mirror that lays its files out differently, `{placeholders}` on the left stand for a part of a path segment and are filled in on the right. `file://` URLs work too, for a mirror that is a directory.

`just prefetch --list [group…]` prints every download as it would be fetched, with its checksum and destination, and fetches nothing: use it to try rules, or to fill a mirror.

## Not covered

- **Flutter artifacts outside Flatpak** (Dart SDK, engine): Flutter pins none of them. `FLUTTER_STORAGE_BASE_URL` works, on trust.
- **Android SDK, NDK and CMake**: no mirror setting; install them beforehand.
- **The Gradle distribution and Gradle dependencies**: the init script above moves the dependencies, on trust. The wrapper downloads the distribution from the URL in `android/gradle/wrapper/gradle-wrapper.properties`, unless it is already in `~/.gradle/wrapper/dists`.
- **Swift packages on iOS and macOS** (flutter_webrtc's `WebRTC.xcframework`, Firebase with `just fcm`): their URLs are in the packages; they are checked against the checksums and revisions of the packages.
- **Container images**: see the table; pulled by tag.
- **`just flatpak-sources`**: it makes the pins, so it has to download from the origins.
