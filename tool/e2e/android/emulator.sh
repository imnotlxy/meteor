#!/usr/bin/env bash
# What tool/e2e/remote.sh runs on the Mac under the lock of
# tool/e2e/android/hold.sh for a run on the Android emulator there, as
#
#   bash -c <this script> emulator.sh <AVD>
#
# Uses the emulator of that AVD if it runs, or else starts it and stops it
# again at the end, and prints `ready <adb serial> <record>` once it booted.
# The run writes each reverse forward it made on the emulator to the record
# as `<device port> <target>`, such as `tcp:61000 tcp:52000`. It runs until
# its input ends, or the ssh connection does, and then removes those of them
# that still lead to the same target: whatever else shares the adb server
# keeps its own forwards, even one that took over a port of the run's. An
# emulator that a device session of agent-device, such as one of T3 Code,
# has claimed is never used: the run ends with EX_TEMPFAIL.
#
# Runs with the bash of macOS, 3.2.
set -u
avd=$1
busy=75
claims=${AGENT_DEVICE_STATE_DIR:-$HOME/.agent-device}/device-claims

running() {
  local serial
  for serial in $(adb devices | sed -n 's/^\(emulator-[0-9]*\)[[:space:]]*device$/\1/p'); do
    if [ "$(adb -s "$serial" shell getprop ro.boot.qemu.avd_name | tr -d '\r')" = "$avd" ]; then
      echo "$serial"
      return
    fi
  done
}

# Whether a live device session claimed the emulator, by the claim files of
# agent-device: JSON with the device's id, which is its adb serial, and the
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

# The first port pair of the emulator's console and adb that no running
# emulator has.
free_port() {
  local port=5554
  while adb devices | grep -q "^emulator-$port[[:space:]]"; do
    port=$((port + 2))
  done
  echo $port
}

started=
serial=$(running)
port=
if [ -z "$serial" ]; then
  port=$(free_port)
  serial=emulator-$port
fi
if claimed "$serial"; then
  echo "a device session claimed $serial" >&2
  exit $busy
fi
record=
reader=
stop() {
  local forward target
  # SIGKILL: the reader may still be the copy of this shell that bash forks
  # before it runs cat, which would run these traps as well.
  [ -z "$reader" ] || kill -KILL "$reader" 2>/dev/null
  if [ -n "$record" ]; then
    # adb lists `<transport> <device port> <target>`.
    while read -r forward target; do
      [ -n "$forward" ] || continue
      adb -s "$serial" reverse --list </dev/null |
        awk -v forward="$forward" -v target="$target" \
          '$2 == forward && $3 == target { found = 1 } END { exit !found }' &&
        adb -s "$serial" reverse --remove "$forward" </dev/null
    done <"$record"
    rm -f "$record"
  fi
  if [ -n "$started" ]; then
    kill "$started" 2>/dev/null
    wait "$started"
  fi
}
trap stop EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -n "$port" ]; then
  # Without a window, and saving no snapshot, so that the next boot starts
  # from the AVD's own and not from where the scenarios left it.
  emulator -avd "$avd" -port "$port" -no-window -no-boot-anim -no-snapshot-save \
    </dev/null >&2 &
  started=$!
  echo "started the emulator of $avd as $serial, process $started" >&2
fi

# Booted once the system says so; until then adb answers before Android does.
adb -s "$serial" wait-for-device shell \
  'while [ "$(getprop sys.boot_completed)" != 1 ]; do sleep 1; done' || exit
record=$(mktemp "${TMPDIR:-/tmp}/meteor-e2e-reverse.XXXXXX") || exit
echo "ready $serial $record"
# Waited for in the background, as bash only runs a trap once the command in
# the foreground ended.
cat <&0 >/dev/null &
reader=$!
wait "$reader"
