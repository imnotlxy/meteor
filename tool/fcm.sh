#!/usr/bin/env bash
# Adds or removes Firebase Cloud Messaging. The committed tree builds without
# Firebase; Play Store, iOS and macOS release builds run `enable` first.
#
# Usage: tool/fcm.sh enable|disable|lock
set -euo pipefail

cd "$(dirname "$0")/.."
registration=lib/services/push/fcm_registration.dart
fcm_lock=packages/meteor_fcm/app.pubspec.lock
swiftpm_pins=packages/meteor_fcm/apple/Package.resolved
xcode_workspaces=(
  ios/Runner.xcworkspace
  ios/Runner.xcodeproj/project.xcworkspace
  macos/Runner.xcworkspace
  macos/Runner.xcodeproj/project.xcworkspace
)
switched_files=(pubspec.yaml pubspec.lock "$registration")

has_dependency() {
  grep -q '^  meteor_fcm:' pubspec.yaml
}

remove_pins() {
  for workspace in "${xcode_workspaces[@]}"; do
    rm -f "$workspace/xcshareddata/swiftpm/Package.resolved"
  done
}

# A failed `flutter pub` must not leave the registration and the dependencies
# disagreeing, so the switched files go back to how they were.
backup=$(mktemp -d)
trap 'rm -rf "$backup"' EXIT
save_state() {
  for file in "${switched_files[@]}"; do
    mkdir -p "$backup/$(dirname "$file")"
    cp "$file" "$backup/$file"
  done
  trap 'restore_state' ERR INT TERM
}
restore_state() {
  trap - ERR INT TERM
  for file in "${switched_files[@]}"; do
    cp "$backup/$file" "$file"
  done
  if [[ "$(cat "$backup/mode")" == disabled ]]; then remove_pins; fi
  echo "tool/fcm.sh: failed; restored ${switched_files[*]}" >&2
  exit 1
}

case "${1:-}" in
  enable)
    if has_dependency; then echo enabled >"$backup/mode"; else echo disabled >"$backup/mode"; fi
    save_state
    # Resolving against the lockfile recorded with FCM keeps the Firebase
    # plugins at the versions the committed Swift pins were made for.
    cp "$fcm_lock" pubspec.lock
    if has_dependency; then
      flutter pub get
    else
      flutter pub add 'meteor_fcm:{"path":"packages/meteor_fcm"}'
    fi
    cp tool/fcm_registration.dart.in "$registration"
    # Without FCM the Apple builds have no remote Swift packages, and Xcode
    # deletes the pins; they are kept with the package and copied in here.
    for workspace in "${xcode_workspaces[@]}"; do
      mkdir -p "$workspace/xcshareddata/swiftpm"
      cp "$swiftpm_pins" "$workspace/xcshareddata/swiftpm/Package.resolved"
    done
    if ! cmp -s pubspec.lock "$fcm_lock"; then
      echo "tool/fcm.sh: the app's dependencies changed since $fcm_lock was recorded; run 'just fcm-lock' and commit it" >&2
    fi
    ;;
  disable)
    echo enabled >"$backup/mode"
    save_state
    if has_dependency; then
      flutter pub remove meteor_fcm
    else
      flutter pub get
    fi
    git checkout HEAD -- "$registration"
    remove_pins
    ;;
  lock)
    if ! has_dependency; then
      echo "tool/fcm.sh: enable FCM first" >&2
      exit 1
    fi
    cp pubspec.lock "$fcm_lock"
    cp macos/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved "$swiftpm_pins"
    echo "Recorded $fcm_lock and $swiftpm_pins"
    ;;
  *)
    echo "usage: $0 enable|disable|lock" >&2
    exit 2
    ;;
esac
