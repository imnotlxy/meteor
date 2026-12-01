flatpak_builder := "flatpak-builder --user --force-clean --disable-updates"
flatpak_manifest := "flatpak/cc.lxy.meteor.yml"

# Install the Flatpak runtimes and SDK extensions the build needs, once
flatpak-deps:
    flatpak install --user flathub org.gnome.Sdk//51 org.gnome.Platform//51 org.freedesktop.Sdk.Extension.rust-stable//26.08 org.freedesktop.Sdk.Extension.llvm22//26.08 org.freedesktop.Sdk.Extension.llvm23//26.08

# Build the Flatpak into flatpak-build without installing it
flatpak:
    {{ flatpak_builder }} flatpak-build {{ flatpak_manifest }}

# Build the Flatpak and install it for the current user
flatpak-install:
    {{ flatpak_builder }} --install flatpak-build {{ flatpak_manifest }}

# Build the Flatpak and package it as a single-file bundle at meteor.flatpak
flatpak-bundle:
    {{ flatpak_builder }} --repo=flatpak-repo flatpak-build {{ flatpak_manifest }}
    flatpak build-bundle flatpak-repo meteor.flatpak cc.lxy.meteor

# Download every Flatpak source, so that `just flatpak-offline` needs no network
flatpak-download:
    {{ flatpak_builder }} --download-only flatpak-build {{ flatpak_manifest }}

# Build the Flatpak from sources downloaded before, without any network
flatpak-offline:
    {{ flatpak_builder }} --disable-download flatpak-build {{ flatpak_manifest }}

# Regenerate flatpak/generated-sources after changing a lock file or the Flutter version on PATH
flatpak-sources:
    tool/flatpak_sources.py

# Fail if flatpak/generated-sources no longer matches the lock files or the Flutter SDK on PATH
flatpak-sources-check:
    tool/flatpak_sources.py --check

# Regenerate assets/licenses/rust_crates.json after changing the Rust dependencies; see docs/licenses.md
# `dart` without `run`: the script imports nothing of the app, and `run` would build the app's native assets first
rust-licenses:
    dart tool/rust_licenses.dart

# Fail when assets/licenses/rust_crates.json differs from Cargo.lock, offline; `cargo fetch --locked` first downloads the crate sources it reads
rust-licenses-check:
    dart tool/rust_licenses.dart --check

# Rewrite the Dart that is generated from Rust: the models of meteor-dto, a method per command and a stream per event; see docs/ffi.md
ffi-gen:
    cargo run --quiet --package meteor-dart-gen
    dart format lib/models/generated lib/services/native/generated

# Download what builds would, checked against their pins, into the caches they read, e.g. `just prefetch flatpak`; see docs/mirrors.md
prefetch *args:
    tool/prefetch.py {{ args }}

# Build the patched libwebrtc for Linux into linux/libwebrtc, which later Linux builds bundle; see docs/libwebrtc.md
libwebrtc cpu=arch() work=(cache_directory() / "meteor-libwebrtc"):
    mkdir -p "{{ work }}"
    flatpak run --share=network --filesystem="{{ justfile_directory() }}" --filesystem="{{ work }}" \
        --cwd="{{ justfile_directory() }}" --command=python3 org.gnome.Sdk//51 \
        tool/libwebrtc/build.py "{{ work }}" --cpu {{ cpu }} --out linux/libwebrtc

# Build the patched libwebrtc.dll for Windows into windows/libwebrtc, from an archive of MSVC and the Windows SDK; see docs/libwebrtc.md
libwebrtc-windows cpu=(if arch() == "aarch64" { "arm64" } else { "x64" }) toolchain=(cache_directory() / "meteor-libwebrtc" / "msvc-sdk.tar") work=(cache_directory() / "meteor-libwebrtc"):
    #!/usr/bin/env bash
    set -euo pipefail
    toolchain="$(realpath "{{ toolchain }}")"
    mkdir -p "{{ work }}"
    flatpak run --share=network --filesystem="{{ justfile_directory() }}" --filesystem="{{ work }}" \
        --filesystem="$toolchain:ro" --cwd="{{ justfile_directory() }}" --command=python3 org.gnome.Sdk//51 \
        tool/libwebrtc/build.py "{{ work }}" --os windows --cpu {{ cpu }} --toolchain "$toolchain" \
        --out windows/libwebrtc

# Check the portal code of the built libwebrtc against a portal of the test's own; see docs/libwebrtc.md
libwebrtc-test *checks:
    tool/libwebrtc/test/run.py {{ checks }}

# Check the built libwebrtc's cameras and screen sharing on a headless desktop of the test's own; see docs/libwebrtc.md
libwebrtc-desktop-test *checks:
    tool/libwebrtc/test/desktop.py {{ checks }}

# On Windows, build the signed MSIX; a test certificate needs importing once, as the output says
msix:
    dart run tool/msix.dart

# Regenerate localizations and fail if any message lacks a translation
l10n:
    @mkdir -p .dart_tool
    flutter gen-l10n
    dart run tool/check_untranslated_messages.dart .dart_tool/l10n_untranslated_messages.json

# Regenerate every platform's app icon from the SVG layers in assets/icon
icons:
    @command -v resvg >/dev/null || { echo "resvg not found; install it with: cargo install resvg --locked" >&2; exit 1; }
    dart run tool/icons.dart

# Compile Firebase Cloud Messaging into the app, for Play Store, iOS and macOS builds
fcm:
    tool/fcm.sh enable

# Remove Firebase Cloud Messaging again, back to the committed build
fcm-off:
    tool/fcm.sh disable

# With FCM enabled, record the app's lockfile and the Swift pins for later `just fcm` runs
fcm-lock:
    tool/fcm.sh lock

# Enable FCM, then build like `just build`, e.g. `just fcm-build appbundle` or `just fcm-build ipa --release`
fcm-build target *args:
    #!/usr/bin/env bash
    set -euo pipefail
    # Enabling FCM changes tracked files, so the clean tree is counted first.
    build_number="$(tool/build_number.sh)"
    play_abis="$(tool/play_abis.sh {{ target }} {{ args }})"
    tool/fcm.sh enable
    flutter build {{ target }} --build-number "$build_number" $play_abis {{ args }}
    case "{{ target }}" in
        ios | ipa | macos) exec dart tool/apple_minimum_versions.dart --flutter-build {{ target }} {{ args }} ;;
    esac

# Build like `flutter build`, numbering Android, iOS and macOS builds by their commit count, app bundles for Play's ABIs and checking Apple builds with tool/apple_minimum_versions.dart, e.g. `just build appbundle`
build target *args:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{ target }}" in
        apk | appbundle)
            build_number="$(tool/build_number.sh)"
            play_abis="$(tool/play_abis.sh {{ target }} {{ args }})"
            exec flutter build {{ target }} --build-number "$build_number" $play_abis {{ args }}
            ;;
        ios | ipa | macos)
            build_number="$(tool/build_number.sh)"
            flutter build {{ target }} --build-number "$build_number" {{ args }}
            exec dart tool/apple_minimum_versions.dart --flutter-build {{ target }} {{ args }}
            ;;
        *) exec flutter build {{ target }} {{ args }} ;;
    esac

# Check every Rust crate on its own, so none builds only thanks to features another crate turns on
crates-check:
    #!/usr/bin/env bash
    set -euo pipefail
    crates=$(cargo metadata --no-deps --format-version 1 | python3 -c 'import json, sys; print(*(p["name"] for p in json.load(sys.stdin)["packages"]))')
    for crate in $crates; do
        for args in "" "--all-targets" "--all-targets --no-default-features" "--all-targets --all-features"; do
            echo "cargo check -p $crate $args" >&2
            cargo check --quiet -p "$crate" $args
        done
    done

# Repeat the Rust tests matching a nextest filter under full CPU load, e.g. `just stress 'test(reconnect)' 50`
stress filter count='20':
    #!/usr/bin/env bash
    set -euo pipefail
    cargo nextest run --help | grep -q -- --stress-count || { echo 'just stress needs cargo-nextest 0.9.103 or newer' >&2; exit 1; }
    cores=$(getconf _NPROCESSORS_ONLN)
    cargo nextest run --workspace --no-run
    trap 'kill $(jobs -p)' EXIT
    for _ in $(seq "$cores"); do yes > /dev/null & done
    cargo nextest run --workspace -E '{{ filter }}' --stress-count {{ count }} --test-threads $((2 * cores))

# Run the end-to-end scenarios against throwaway homeservers, e.g. `just e2e search`
e2e filter="":
    tool/e2e/run.sh {{ filter }}

# Run the end-to-end scenarios with the app on a Windows VM, e.g. `just e2e-windows search`; see docs/testing.md
e2e-windows filter="":
    tool/e2e/remote.sh windows {{ filter }}

# Run the end-to-end scenarios with the app on a Mac, e.g. `just e2e-macos search`; see docs/testing.md
e2e-macos filter="":
    tool/e2e/remote.sh macos {{ filter }}

# Run the end-to-end scenarios with the app on the Android emulator of a Mac, e.g. `just e2e-android search`; see docs/testing.md
e2e-android filter="":
    tool/e2e/remote.sh android {{ filter }}

# Run the end-to-end scenarios with the app on an iOS simulator of a Mac, e.g. `just e2e-ios search`; see docs/testing.md
e2e-ios filter="":
    tool/e2e/remote.sh ios {{ filter }}

# The throwaway MatrixRTC environment, see docs/calls.md: `just rtc up|down|status|env|check|probe`
rtc *args:
    tool/rtc/rtc.sh {{ args }}

# Delete this checkout's build output no build used in the last 2 days, e.g. `just clean-stale --dry-run`
clean-stale *args:
    tool/clean_stale.py {{ args }}
