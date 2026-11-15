#!/usr/bin/env bash
# The part of tool/e2e/remote.sh for iOS, on the Mac in its copy of the
# checkout, for the app build.sh built, on the simulator device
# SIMULATOR_UDID names. For one scenario, as the first argument says:
#
#   run <scenario> <homeservers>  installs the app anew, starts it with what
#                                 the scenario's environment says, prints what
#                                 it prints and exits with the status it ends
#                                 with
#   stop <scenario>               ends the app, if it still runs
#   collect <scenario>            writes the scenario's output as a tar
#   remove <scenario>             uninstalls the app, and with it its data
#
# The app's data container is the scenario's own, as only the app has it and
# the app is installed anew before each scenario. Its bundle is never
# Meteor's, whose data stays as it is.
#
# Runs with the bash of macOS, 3.2.
set -euo pipefail
cd "$(dirname "$0")/../../.."

bundle=cc.lxy.meteor.e2e
state=$PWD/build/e2e/ios
device=$SIMULATOR_UDID
action=$1
scenario=$2
[[ $scenario =~ ^[a-z0-9_]+$ ]] || {
  echo "no scenario \"$scenario\"" >&2
  exit 64
}

container() {
  xcrun simctl get_app_container "$device" "$bundle" data
}

uninstall() {
  xcrun simctl uninstall "$device" "$bundle"
}

case $action in
  run)
    homeservers=$3
    [[ $homeservers =~ ^http://127\.0\.0\.1:[0-9]+/[A-Za-z0-9_-]+/$ ]] || {
      echo "no homeservers at \"$homeservers\"" >&2
      exit 64
    }
    uninstall
    xcrun simctl install "$device" "$(cat "$state/app")"
    # What a user would allow when asked, which uninstalling takes back.
    for service in microphone camera photos; do
      xcrun simctl privacy "$device" grant "$service" "$bundle"
    done
    data=$(container)
    mkdir "$data/e2e-output"
    audio_input=$(tool/e2e/macos/audio_input.sh)
    # simctl hands the variables with this prefix to the app, without it,
    # and passes on what it prints until it ends, but not its exit status,
    # which its last line says instead.
    SIMCTL_CHILD_METEOR_E2E_SCENARIO=$scenario \
      SIMCTL_CHILD_METEOR_E2E_WORK_DIR=$data \
      SIMCTL_CHILD_METEOR_E2E_OUTPUT_DIR=$data/e2e-output \
      SIMCTL_CHILD_METEOR_E2E_HOMESERVERS=$homeservers \
      SIMCTL_CHILD_METEOR_E2E_HEADLESS=$(cat "$state/headless") \
      SIMCTL_CHILD_METEOR_E2E_AUDIO_INPUT=$audio_input \
      xcrun simctl launch --console-pty "$device" "$bundle" </dev/null 2>&1 |
      awk '
        { sub(/\r$/, "") }
        { print; fflush() }
        index($0, "scenario ended with exit status ") == 1 {
          status = substr($0, 33) + 0
        }
        END {
          if (status == "") {
            print "the app ended without an exit status"
            exit 1
          }
          exit status
        }'
    ;;
  stop)
    xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
    ;;
  collect)
    data=$(container 2>/dev/null) || data=
    if [ -n "$data" ] && [ -d "$data/e2e-output" ]; then
      tar -c -C "$data/e2e-output" .
    else
      tar -c -T /dev/null
    fi
    ;;
  remove)
    uninstall
    ;;
  *)
    echo "no action \"$action\"" >&2
    exit 64
    ;;
esac
