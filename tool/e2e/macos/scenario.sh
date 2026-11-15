#!/usr/bin/env bash
# The part of tool/e2e/remote.sh on the Mac, in its copy of the checkout. For
# one scenario, as the first argument says:
#
#   run <scenario> <homeservers>  starts the app built by build.sh on the
#                                 desktop, with a home directory and an output
#                                 directory of the scenario's own, prints what
#                                 it prints and exits with its status
#   stop <scenario>               ends what run started, if it still runs
#   collect <scenario>            writes the output directory as a tar
#   remove <scenario>             removes the scenario's directories
#
# The app is the one process of the scenario, started from the ssh session,
# which may draw on the desktop of the user logged in at the console as long
# as that is the same user.
set -euo pipefail
cd "$(dirname "$0")/../../.."

state=$PWD/build/e2e/macos
action=$1
scenario=$2
[[ $scenario =~ ^[a-z0-9_]+$ ]] || {
  echo "no scenario \"$scenario\"" >&2
  exit 64
}
work=$state/work/$scenario
out=$state/out/$scenario

remove() {
  local dir
  for dir in "$work" "$out"; do
    [ -e "$dir" ] || continue
    echo "removing $dir"
    rm -rf "$dir"
  done
}

executable() {
  local app
  app=$(cat "$state/app")
  echo "$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' \
    "$app/Contents/Info.plist")"
}

case $action in
  run)
    remove
    mkdir -p "$work/home" "$work/tmp" "$out"
    audio_input=$(tool/e2e/macos/audio_input.sh)
    status=0
    # Foundation takes the home directory from CFFIXED_USER_HOME, and with
    # it Application Support and the caches, so the app keeps away from the
    # data of the user it runs as; the rest reads HOME.
    env HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" \
      METEOR_E2E_SCENARIO="$scenario" \
      METEOR_E2E_WORK_DIR="$work" \
      METEOR_E2E_OUTPUT_DIR="$out" \
      METEOR_E2E_HOMESERVERS="$3" \
      METEOR_E2E_HEADLESS="$(cat "$state/headless")" \
      METEOR_E2E_AUDIO_INPUT="$audio_input" \
      "$(executable)" </dev/null 2>&1 &
    echo $! >"$work/pid"
    wait $! || status=$?
    echo "$status" >"$work/status"
    exit "$status"
    ;;
  stop)
    [ -f "$work/pid" ] || exit 0
    pid=$(cat "$work/pid")
    # Only while run has not written its status, and the process is the
    # app, is that PID still its own and not some other process's.
    if [ ! -f "$work/status" ] && [ "$(ps -p "$pid" -o comm= || true)" = "$(executable)" ]; then
      kill -KILL "$pid" || true
    fi
    ;;
  collect)
    tar -c -C "$out" .
    ;;
  remove)
    remove
    ;;
  *)
    echo "no action \"$action\"" >&2
    exit 64
    ;;
esac
