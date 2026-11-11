#!/bin/bash
# Builds and runs the checks in main.swift. With arguments, runs the checks
# binary with them instead (`run.sh qr TEXT FILE`).
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -o "$out/checks" \
    "$here/checks/main.swift" "$here/Shared/TestCameraProtocol.swift" \
    "$here/Extension/CameraModel.swift" "$here/Extension/FrameRenderer.swift"
"$out/checks" "$@"
