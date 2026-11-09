flatpak_builder := "flatpak-builder --user --force-clean --disable-updates"
flatpak_manifest := "flatpak/cc.lxy.meteor.yml"

# Install the Flatpak runtimes and SDK extensions the build needs, once
flatpak-deps:
    flatpak install --user flathub org.gnome.Sdk//51 org.gnome.Platform//51 org.freedesktop.Sdk.Extension.rust-stable//26.08 org.freedesktop.Sdk.Extension.llvm22//26.08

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

# Enable FCM, then build, e.g. `just fcm-build appbundle` or `just fcm-build ipa --release`
fcm-build target *args: fcm
    flutter build {{ target }} {{ args }}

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

# The throwaway MatrixRTC environment, see docs/calls.md: `just rtc up|down|status|env|check|probe`
rtc *args:
    tool/rtc/rtc.sh {{ args }}

# Delete this checkout's build output no build used in the last 2 days, e.g. `just clean-stale --dry-run`
clean-stale *args:
    tool/clean_stale.py {{ args }}
