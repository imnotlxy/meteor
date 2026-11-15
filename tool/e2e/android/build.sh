#!/usr/bin/env bash
# The build of tool/e2e/remote.sh for Android, on the Mac in its copy of the
# checkout: meteor-headless for Android, and the app with every scenario in it,
# as run.sh builds it on Linux, carrying meteor-headless. The app is one of
# its own, cc.lxy.meteor.e2e (android/app/build.gradle.kts), which this
# installs on the emulator ANDROID_SERIAL names, next to any Meteor there.
set -euo pipefail

package=cc.lxy.meteor.e2e
libs=$PWD/build/e2e/android/jniLibs
mkdir -p "$libs/arm64-v8a"
flutter pub get >/dev/null

# The NDK's clang for the app's minimum API level, as for the hub.
ndk=$(ls -d "$ANDROID_HOME"/ndk/* | tail -n 1)
tools=$(echo "$ndk"/toolchains/llvm/prebuilt/*/bin)
export CC_aarch64_linux_android=$tools/aarch64-linux-android29-clang
export CXX_aarch64_linux_android=$tools/aarch64-linux-android29-clang++
export AR_aarch64_linux_android=$tools/llvm-ar
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=$CC_aarch64_linux_android
cargo rustc -p headless --bin meteor-headless --target aarch64-linux-android \
  -- -C strip=symbols
target=$(cargo metadata --no-deps --format-version 1 |
  sed -n 's/.*"target_directory":"\([^"]*\)".*/\1/p')
# Packed as a library, as Android extracts nothing else.
cp "$target/aarch64-linux-android/debug/meteor-headless" \
  "$libs/arm64-v8a/libmeteor_headless.so"

flutter build apk --debug --no-pub --target-platform android-arm64 \
  --target build/e2e/scenarios.dart -P meteorE2eJniLibs="$libs" \
  --dart-define=INTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false
apk=build/app/outputs/flutter-apk/app-debug.apk

# Installing an app of Meteor's own package would replace Meteor.
aapt2=$(ls -d "$ANDROID_HOME"/build-tools/* | tail -n 1)/aapt2
built=$("$aapt2" dump packagename "$apk")
[ "$built" = "$package" ] || {
  echo "the build is $built, not $package" >&2
  exit 1
}
# Replacing the app would need room for both on the emulator's small disk.
if adb shell pm list packages "$package" | tr -d '\r' | grep -qx "package:$package"; then
  adb uninstall "$package" >/dev/null
fi
adb install -t "$apk"
