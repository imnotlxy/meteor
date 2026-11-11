#!/bin/bash
# Builds the test camera with automatic signing and, with --install, puts it in
# /Applications/MeteorTestCamera.app and asks the system to activate the extension.
#
# Needs DEVELOPMENT_TEAM. Without an Xcode account, sign through an App Store
# Connect API key: ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
out=${TESTCAMERA_BUILD_DIR:-$here/build}
app=/Applications/MeteorTestCamera.app
: "${DEVELOPMENT_TEAM:?set DEVELOPMENT_TEAM to the Apple Developer Team ID}"

auth=()
if [[ -n ${ASC_KEY_PATH:-} ]]; then
    auth=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "${ASC_KEY_ID:?}" -authenticationKeyIssuerID "${ASC_ISSUER_ID:?}")
fi

# The system only replaces an activated extension with one of a different version.
version=$(date -u +%Y%m%d%H%M%S)
xcodebuild -project "$here/TestCamera.xcodeproj" -target MeteorTestCamera -configuration Release \
    -allowProvisioningUpdates "${auth[@]}" \
    DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" CURRENT_PROJECT_VERSION="$version" \
    SYMROOT="$out" OBJROOT="$out/obj" build
echo "built $out/Release/MeteorTestCamera.app ($version)"

if [[ ${1:-} == --install ]]; then
    # The bundle directory itself may be all the user can write in /Applications.
    [[ -d $app ]] || mkdir "$app"
    rm -rf "$app/Contents"
    ditto "$out/Release/MeteorTestCamera.app" "$app"
    "$app/Contents/MacOS/MeteorTestCamera" install
fi
