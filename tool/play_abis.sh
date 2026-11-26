#!/usr/bin/env bash
# Prints the `--target-platform` of app bundles, the ABIs Play serves Meteor
# to, unless the build arguments already choose platforms. Flutter's own
# default could change with its releases, while what the bundle carries is
# part of what goes to the store.
#
# Usage: tool/play_abis.sh <flutter build target> [flutter build arguments]
set -euo pipefail

[ "${1:-}" = appbundle ] || exit 0
shift
for argument in "$@"; do
  case "$argument" in
    --target-platform | --target-platform=*) exit 0 ;;
  esac
done
echo --target-platform android-arm,android-arm64,android-x64
