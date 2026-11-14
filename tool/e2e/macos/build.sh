#!/usr/bin/env bash
# The build of tool/e2e/remote.sh on the Mac, in its copy of the checkout: the
# app with every scenario in it, as run.sh builds it on Linux, and
# meteor-headless. Leaves their paths in build/e2e/macos.
set -euo pipefail

state=build/e2e/macos
mkdir -p "$state"
flutter pub get >/dev/null
# Signed for this Mac only and entitled to nothing, see E2E.entitlements.
# Settings given to xcodebuild hold for every target.
export FLUTTER_XCODE_CODE_SIGN_IDENTITY=-
export FLUTTER_XCODE_CODE_SIGN_STYLE=Manual
export FLUTTER_XCODE_DEVELOPMENT_TEAM=
export FLUTTER_XCODE_PROVISIONING_PROFILE_SPECIFIER=
export FLUTTER_XCODE_CODE_SIGN_ENTITLEMENTS=$PWD/tool/e2e/macos/E2E.entitlements
# macOS keeps the state of an app's windows by its signing identifier, which
# is the bundle identifier unless given, and the Mac's own Meteor has that.
export FLUTTER_XCODE_OTHER_CODE_SIGN_FLAGS=--identifier=cc.lxy.meteor.e2e
flutter build macos --debug --no-pub --target build/e2e/scenarios.dart \
  --dart-define=INTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false |
  tee "$state/flutter-build.log"
app=$(sed -n 's/.*Built \(build\/macos\/.*\.app\).*/\1/p' "$state/flutter-build.log")
[ -n "$app" ] || {
  echo "the build named no app" >&2
  exit 1
}
echo "$PWD/$app" >"$state/app"
cargo build -p headless --bin meteor-headless
target=$(cargo metadata --no-deps --format-version 1 |
  sed -n 's/.*"target_directory":"\([^"]*\)".*/\1/p')
echo "$target/debug/meteor-headless" >"$state/headless"
