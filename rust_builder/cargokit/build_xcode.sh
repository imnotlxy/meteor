#!/bin/sh
# Builds the hub static library from an app Runner target so it can be
# force-loaded into the process.
set -e

BASEDIR=$(dirname "$0")

# Workaround for https://github.com/dart-lang/pub/issues/4010
BASEDIR=$(cd "$BASEDIR" ; pwd -P)

# Remove Xcode SDK from path. Otherwise this breaks tool compilation when building iOS.
NEW_PATH=`echo "$PATH" | tr ":" "\n" | grep -v "Contents/Developer/" | tr "\n" ":"`
export PATH=${NEW_PATH%?}

# Platform name (macosx, iphoneos, iphonesimulator)
export CARGOKIT_DARWIN_PLATFORM_NAME=$PLATFORM_NAME

# Active architectures (arm64, armv7, x86_64), space separated.
export CARGOKIT_DARWIN_ARCHS=$ARCHS

# Current build configuration (Debug, Release)
export CARGOKIT_CONFIGURATION=$CONFIGURATION

# Path to directory containing Cargo.toml.
export CARGOKIT_MANIFEST_DIR=$1

# Temporary directory for build artifacts. Targets other than the Runner
# (the notification service extension) point this at the Runner's directory so
# the Rust crate is compiled once per build instead of once per target.
export CARGOKIT_TARGET_TEMP_DIR="${CARGOKIT_TARGET_TEMP_DIR:-${TARGET_TEMP_DIR}/cargokit_hub}"

# Output directory for final artifacts (force-loaded from the Runner).
export CARGOKIT_OUTPUT_DIR=$BUILT_PRODUCTS_DIR

# Directory to store built tool artifacts.
export CARGOKIT_TOOL_TEMP_DIR="${CARGOKIT_TOOL_TEMP_DIR:-${TARGET_TEMP_DIR}/cargokit_build_tool}"

# Directory inside root project. Not necessarily the top level directory of root project.
export CARGOKIT_ROOT_PROJECT_DIR=$SRCROOT

for flutter_env in \
  "$PROJECT_DIR/Flutter/ephemeral/flutter_export_environment.sh" \
  "$PROJECT_DIR/Flutter/flutter_export_environment.sh"
do
  if [ -f "$flutter_env" ]; then
    # shellcheck disable=SC1090
    . "$flutter_env"
  fi
done

sh "$BASEDIR/run_build_tool.sh" build-pod "$@"
