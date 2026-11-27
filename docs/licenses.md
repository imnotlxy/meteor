# Licenses

Settings → About → Open source licenses lists everything in Flutter's `LicenseRegistry`, in three groups:

- **Sounds**: the credits of the shipped sounds, `lib/services/sound_licenses.dart` (and `assets/sounds/CREDITS.md`).
- **Flutter and Dart packages**: the `NOTICES` file Flutter builds into every app.
- **Rust crates**: `assets/licenses/rust_crates.json`, registered by `lib/services/rust_licenses.dart` with the crates linked on the running system.

## Rust crates

`just rust-licenses` (`tool/rust_licenses.dart`) writes the asset. For each operating system it asks `cargo tree` which crates the libraries the build hooks bundle (`hub`, `meteor_files`, `meteor_gstreamer`), and the Flatpak's UnifiedPush helper (`unifiedpush-helper`), link with their default features, for every Rust target of that system, following only normal dependencies and no proc macros, so build and dev dependencies and what only runs at compile time stay out. The workspace's own crates are left out too. Each crate brings the license files of its package (`COPYING*`, `NOTICE*`, any name with `LICENSE` or `LICENCE` in it such as `MIT-LICENSE.txt`, and `license-file` from its manifest); the asset stores every text once.

Each crate must bring the full text of the licenses its manifest's `license` expression names: of one alternative of an `OR`, of every part of an `AND`. The tool tells a full text from a license name, an SPDX line or a bare copyright notice by passages every full text of that license has (`_licensePassages`), and fails naming the crates whose texts lack them.

The asset is committed rather than written by the build hook, so a dependency update shows which licenses came and went in its diff, and builds, including the offline Flatpak build, need nothing beyond cargo. Git keeps it with LF line endings on every system (`.gitattributes`). `flutter test` only checks the committed asset (`test/tool/rust_licenses_test.dart`); `just rust-licenses-check` generates it anew from `Cargo.lock`, offline, and fails when it differs. It reads the sources of the crates of every system, so run `cargo fetch --locked` once before it. Run the check before merging a change to `Cargo.lock` or the tool.

After changing a Rust dependency, run `just rust-licenses` and commit the asset. When it fails because a crate's package lacks the full text of its license, take the license files from the crate's repository into `tool/rust_licenses/` and name them for the crate, or for `name@version`, in `supplementedLicenses`; they are added to the texts the package ships. When the crate's license is new to the tool, add its passages to `_licensePassages`. It also fails for supplied texts that no crate needs any more. When a hook starts building its library for another system, or the app for another target, change `_libraries` or `_targets` in the tool to match.
