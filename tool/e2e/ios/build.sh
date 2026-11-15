#!/usr/bin/env bash
# The build of tool/e2e/remote.sh for iOS, on the Mac in its copy of the
# checkout: the app with every scenario in it, as run.sh builds it on Linux,
# for the simulator, and meteor-headless for the simulator, for the scenarios
# to start. Leaves their paths in build/e2e/ios.
#
# The app is one of its own, cc.lxy.meteor.e2e, labelled Meteor E2E: the
# simulator build of Meteor with that bundle identifier, without its app
# extensions and signed for the simulator with none of Meteor's entitlements
# (E2E.entitlements), so that neither the Xcode project nor any build of
# Meteor changes, and the app never reaches the group container of a Meteor
# on the same simulator.
set -euo pipefail

bundle=cc.lxy.meteor.e2e
state=$PWD/build/e2e/ios
mkdir -p "$state"
flutter pub get >/dev/null

# The simulator takes an app's entitlements from a section of its executable
# that the linker writes, not from its signature. Settings given to
# xcodebuild hold for every target.
export FLUTTER_XCODE_CODE_SIGN_ENTITLEMENTS=$PWD/tool/e2e/ios/E2E.entitlements
flutter build ios --simulator --debug --no-pub --target build/e2e/scenarios.dart \
  --dart-define=INTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false |
  tee "$state/flutter-build.log"
built=$(sed -n 's/.*Built \(build\/ios\/.*\.app\).*/\1/p' "$state/flutter-build.log")
[ -n "$built" ] || {
  echo "the build named no app" >&2
  exit 1
}
app=$state/Meteor\ E2E.app
rm -rf "$app"
cp -R "$built" "$app"
rm -rf "$app/PlugIns"
plist=$app/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle" \
  -c "Set :CFBundleDisplayName Meteor E2E" "$plist"
codesign --force --sign - --entitlements tool/e2e/ios/E2E.entitlements \
  --timestamp=none "$app"
echo "$app" >"$state/app"

cargo build -p headless --bin meteor-headless --target aarch64-apple-ios-sim
target=$(cargo metadata --no-deps --format-version 1 |
  sed -n 's/.*"target_directory":"\([^"]*\)".*/\1/p')
echo "$target/aarch64-apple-ios-sim/debug/meteor-headless" >"$state/headless"

# Installed anew, as replacing it would keep the data of the last run.
xcrun simctl uninstall "$SIMULATOR_UDID" "$bundle"
xcrun simctl install "$SIMULATOR_UDID" "$app"
