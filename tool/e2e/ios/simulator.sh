#!/usr/bin/env bash
# What tool/e2e/remote.sh runs on the Mac under the lock of
# tool/e2e/macos/hold.sh for a run on an iOS simulator there, as
#
#   bash -c <this script> simulator.sh <device name>
#
# The run has a simulator device of its own, by that name, which this makes
# if the Mac has none yet, as the other devices there hold the data of
# whatever else used them. Uses it if it runs, or else boots it and shuts it
# down again at the end, and prints `ready <udid>` once it booted. It runs
# until its input ends, or the ssh connection does. A device that a device
# session of agent-device, such as one of T3 Code, has claimed is never used:
# the run ends with EX_TEMPFAIL.
#
# Runs with the bash of macOS, 3.2.
set -u
name=$1
busy=75
claims=${AGENT_DEVICE_STATE_DIR:-$HOME/.agent-device}/device-claims
# A phone of the size the scenarios are written for, on the newest runtime.
device_type=com.apple.CoreSimulator.SimDeviceType.iPhone-17

# `<udid> <state>` of the device, from lines such as
# `    Meteor E2E (<udid>) (Shutdown) `.
device() {
  xcrun simctl list devices available |
    awk -v name="$name" '
      index($0, "    " name " (") == 1 {
        rest = substr($0, length(name) + 7)
        if (match(rest, /^[0-9A-F-]+\) \(/)) {
          udid = substr(rest, 1, RLENGTH - 3)
          state = substr(rest, RLENGTH + 1)
          sub(/\).*/, "", state)
          print udid, state
          found++
        }
      }
      END { if (found > 1) exit 2 }'
}

# Whether a live device session claimed the device, by the claim files of
# agent-device: JSON with the device's id, which is its udid, and the
# owner's pid.
claimed() {
  local claim
  for claim in "$claims"/*.json; do
    [ -f "$claim" ] || continue
    [ "$(plutil -extract device.id raw -o - "$claim" 2>/dev/null)" = "$1" ] || continue
    ! plutil -extract abandonedAtMs raw -o - "$claim" >/dev/null 2>&1 || continue
    kill -0 "$(plutil -extract ownerPid raw -o - "$claim" 2>/dev/null)" 2>/dev/null && return 0
  done
  return 1
}

found=$(device) || {
  echo "more than one device is named \"$name\"" >&2
  exit 1
}
if [ -z "$found" ]; then
  xcrun simctl create "$name" "$device_type" >&2 || exit
  found=$(device) || exit
fi
udid=${found%% *}
state=${found#* }
if claimed "$udid"; then
  echo "a device session claimed $udid" >&2
  exit $busy
fi

booted=
reader=
stop() {
  # SIGKILL: the reader may still be the copy of this shell that bash forks
  # before it runs cat, which would run these traps, and shut down twice.
  [ -z "$reader" ] || kill -KILL "$reader" 2>/dev/null
  if [ -n "$booted" ]; then
    echo "shutting down $udid" >&2
    xcrun simctl shutdown "$udid" >&2
  fi
}
trap stop EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$state" != Booted ]; then
  booted=1
  echo "booting $name, $udid" >&2
fi
xcrun simctl bootstatus "$udid" -b >/dev/null || exit
echo "ready $udid"
# Waited for in the background, as bash only runs a trap once the command in
# the foreground ended.
cat <&0 >/dev/null &
reader=$!
wait "$reader"
