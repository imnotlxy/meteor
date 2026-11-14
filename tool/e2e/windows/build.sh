#!/usr/bin/env bash
# The build of tool/e2e/windows.sh, on the Windows machine in its copy of the
# checkout: the app with every scenario in it, as run.sh builds it on Linux,
# and meteor-headless. Leaves their paths in build/e2e/windows.
set -euo pipefail

state=build/e2e/windows
mkdir -p "$state"
flutter pub get >/dev/null
flutter build windows --debug --no-pub --target build/e2e/scenarios.dart \
  --dart-define=INTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false |
  tee "$state/flutter-build.log"
app=$(sed -n 's/.*Built \(build\\windows\\.*\.exe\).*/\1/p' "$state/flutter-build.log")
[ -n "$app" ] || {
  echo "the build named no app" >&2
  exit 1
}
cygpath -u "$app" >"$state/app"
cargo build -p headless --bin meteor-headless
target=$(cargo metadata --no-deps --format-version 1 |
  sed -n 's/.*"target_directory":"\([^"]*\)".*/\1/p' | sed 's/\\\\/\\/g')
cygpath -m "$target/debug/meteor-headless.exe" >"$state/headless"
