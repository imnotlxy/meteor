#!/usr/bin/env bash
# Runs the end-to-end scenarios whose file name contains the optional filter
# with the app on another machine, one after another, and the homeservers
# here, see docs/testing.md:
#
#   tool/e2e/remote.sh windows|macos|android|ios [filter]
#
#   E2E_WINDOWS, E2E_MACOS,    ssh destination of that machine, whose shell
#   E2E_ANDROID, E2E_IOS       starts bash with flutter and cargo on the PATH,
#                              for Android a Mac with the Android SDK
#   E2E_WINDOWS_CHECKOUT,      its copy of this checkout, for Windows as a
#   E2E_MACOS_CHECKOUT,        Git Bash path
#   E2E_ANDROID_CHECKOUT,
#   E2E_IOS_CHECKOUT
#   E2E_ANDROID_AVD            the emulator's AVD, meteor-play by default
#   E2E_IOS_DEVICE             the name of the simulator device the run has
#                              to itself, Meteor E2E by default
#
# The homeservers listen on 127.0.0.1 here and the app reaches them on
# 127.0.0.1 there, through the ssh connection of tool/e2e/remote/launcher.dart.
# That connection also holds a lock there (tool/e2e/windows/hold.ps1,
# tool/e2e/macos/hold.sh), so that only one run at a time uses the desktop of
# the user it logs in as, or the Android emulator, which
# tool/e2e/android/emulator.sh starts if needed, or the iOS simulator, which
# tool/e2e/ios/simulator.sh boots if needed; on to the emulator's 127.0.0.1,
# the launcher forwards with adb, while the simulator shares the Mac's.
#
# The copy gets this checkout's files (tool/e2e/remote/sync.sh), then
# tool/e2e/<platform>/build.sh builds the app and meteor-headless there, and
# tool/e2e/<platform>/scenario.sh runs each scenario with a user profile,
# home directory or app container of its own, under build/e2e/<platform> or in
# the simulator there, which only that script creates and removes.
# Screenshots and logs end up in E2E_OUT, by default a new directory under
# build/e2e, laid out as with run.sh.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
cd "$repo"
platform=${1:-}
filter=${2:-}
case $platform in
  windows | macos | android | ios) ;;
  *)
    echo "usage: remote.sh windows|macos|android|ios [filter]" >&2
    exit 64
    ;;
esac
destination_setting=E2E_${platform^^}
checkout_setting=${destination_setting}_CHECKOUT

for setting in "$destination_setting" "$checkout_setting"; do
  [ -n "${!setting:-}" ] || {
    echo "$setting is not set; see docs/testing.md" >&2
    exit 1
  }
done
destination=${!destination_setting}
remote_checkout=${!checkout_setting}
for tool in base64 bwrap flock iconv ssh sha1sum; do
  command -v "$tool" >/dev/null || {
    echo "$tool not found; see docs/testing.md" >&2
    exit 1
  }
done

# The same lock as run.sh's, as both write the entry point and build/e2e.
exec 9<"$repo"
flock --nonblock 9 || {
  echo "another end-to-end run is using $repo" >&2
  exit 1
}

there() {
  ssh -q -o BatchMode=yes "$destination" "$@"
}
checkout=$(printf %q "$remote_checkout")

scenarios=$(
  for scenario_file in integration_test/*_test.dart; do
    scenario=$(basename "$scenario_file" _test.dart)
    [[ $scenario != *"$filter"* ]] || echo "$scenario"
  done
)
if [ -z "$scenarios" ]; then
  echo "no scenario matches \"$filter\"" >&2
  exit 1
fi
scenario_count=$(wc -l <<<"$scenarios")

mkdir -p build/e2e
if [ -z "${E2E_OUT:-}" ]; then
  E2E_OUT=$(mktemp -d "build/e2e/$(date +%Y%m%d-%H%M%S).XXXXXX")
fi
mkdir -p "$E2E_OUT"
E2E_OUT=$(cd "$E2E_OUT" && pwd)

continuwuity=$(tool/e2e/homeservers/continuwuity.sh)
tool/e2e/entry.sh >build/e2e/scenarios.dart

on_there() {
  there "cd $checkout && ${device_setting}tool/e2e/$platform/scenario.sh $*" </dev/null
}
# A scenario cut short leaves nothing running or stored on the other machine.
current=
# Which emulator adb on the other machine talks to, for Android, or which
# simulator device simctl does, for iOS.
device_setting=

work=$(mktemp -d)
mkfifo "$work/tunnel" "$work/launcher"
control=$work/ssh

# The ssh connection that the homeservers are reached through and that holds
# the lock there, from before the copy until the cleanup is over. It ends
# when its input does, which is when this script closes it last, or exits.
case $platform in
  windows)
    # Its input reaches it through cat, a Git Bash process, which ends with
    # the session even when this end disappears without a word, while
    # PowerShell would outlive it; cat in turn has to go once PowerShell
    # gave up.
    hold="powershell -NoProfile -NonInteractive -EncodedCommand $(
      iconv -f UTF-8 -t UTF-16LE tool/e2e/windows/hold.ps1 | base64 -w 0
    ) < <(cat); status=\$?; kill \$! 2>/dev/null; exit \$status"
    ;;
  macos)
    # Sent along, as the copy there may not have it yet.
    hold="bash -c $(printf %q "$(cat tool/e2e/macos/hold.sh)")"
    ;;
  android)
    hold="bash -c $(printf %q "$(cat tool/e2e/macos/hold.sh)") hold.sh \
      bash -c $(printf %q "$(cat tool/e2e/android/emulator.sh)") emulator.sh \
      $(printf %q "${E2E_ANDROID_AVD:-meteor-play}")"
    ;;
  ios)
    hold="bash -c $(printf %q "$(cat tool/e2e/macos/hold.sh)") hold.sh \
      bash -c $(printf %q "$(cat tool/e2e/ios/simulator.sh)") simulator.sh \
      $(printf %q "${E2E_IOS_DEVICE:-Meteor E2E}")"
    ;;
esac
exec {tunnel}> >(exec ssh -q -o BatchMode=yes -M -S "$control" "$destination" "$hold" \
  >"$work/tunnel" 2>>"$E2E_OUT/tunnel.log" 9<&-)
tunnel_pid=$!
# Kept open, as ssh would end on writing to a pipe no one reads.
exec {tunnel_output}<"$work/tunnel"
# Ready, and for Android the emulator's adb serial and the record of the
# reverse forwards the launcher makes there, or for iOS the simulator's udid.
read -r ready device reverse_record <&"$tunnel_output" || ready=
device=${device%$'\r'}
reverse_record=${reverse_record%$'\r'}
if [ "${ready%$'\r'}" != ready ]; then
  exec {tunnel}>&-
  status=0
  wait "$tunnel_pid" || status=$?
  rm -rf "$work"
  if [ "$status" = 75 ]; then
    echo "another end-to-end run, or whatever else takes the lock or the emulator there, is using $destination, see $E2E_OUT/tunnel.log" >&2
  else
    echo "ssh to $destination ended with $status, see $E2E_OUT/tunnel.log" >&2
  fi
  exit 1
fi

case $platform in
  android) device_setting="ANDROID_SERIAL=$(printf %q "$device") " ;;
  ios) device_setting="SIMULATOR_UDID=$(printf %q "$device") " ;;
esac

# The launcher lives in a PID namespace of its own, so that it and the
# homeservers it started die with this script, however it ends. It ends by
# itself once its standard input closes.
secret=$(head -c 24 /dev/urandom | base64 | tr '+/' '-_')
exec {launcher}> >(exec bwrap --die-with-parent --unshare-pid --dev-bind / / --proc /proc \
  dart tool/e2e/remote/launcher.dart "$control" "$secret" "$continuwuity" \
  "$work" "$E2E_OUT" ${reverse_record:+"$device" "$reverse_record"} >"$work/launcher" 2>>"$E2E_OUT/launcher.log" 9<&- {tunnel}>&- {tunnel_output}<&-)
launcher_pid=$!
trap '[ -z "$current" ] || { on_there stop "$current"; on_there remove "$current"; }
  exec {launcher}>&-
  wait "$launcher_pid" || true
  exec {tunnel}>&-
  wait "$tunnel_pid" || true
  rm -rf "$work"' EXIT
read -r launcher_port <"$work/launcher" || {
  echo "the launcher did not start, see $E2E_OUT/launcher.log" >&2
  exit 1
}
homeservers=http://127.0.0.1:$launcher_port/$secret/

echo "copying the checkout"
tool/e2e/remote/sync.sh "$remote_checkout" build/e2e/scenarios.dart -- \
  ssh -q -o BatchMode=yes "$destination"

echo "building, see $E2E_OUT/build.log"
there "cd $checkout && ${device_setting}tool/e2e/$platform/build.sh" </dev/null >"$E2E_OUT/build.log" 2>&1 || {
  echo "the build failed, see $E2E_OUT/build.log" >&2
  exit 1
}

failed=()
skipped=()
while read -r scenario; do
  echo "== $scenario"
  current=$scenario
  mkdir -p "$E2E_OUT/$scenario"
  status=0
  # The time limit only guards against a hang.
  timeout --foreground 30m ssh -q -o BatchMode=yes "$destination" \
    "cd $checkout && ${device_setting}tool/e2e/$platform/scenario.sh run $scenario $homeservers" \
    </dev/null 9<&- | tee "$E2E_OUT/$scenario/app.log" || status=$?
  on_there stop "$scenario"
  on_there collect "$scenario" | tar --extract --directory "$E2E_OUT/$scenario"
  on_there remove "$scenario"
  current=
  [ "$status" = 0 ] || failed+=("$scenario")
  ! grep -q '^skipped on ' "$E2E_OUT/$scenario/app.log" || skipped+=("$scenario")
done <<<"$scenarios"

echo "output: $E2E_OUT"
if [ ${#skipped[@]} != 0 ]; then
  echo "skipped here: ${skipped[*]}"
fi
if [ ${#failed[@]} != 0 ]; then
  echo "failed: ${failed[*]}" >&2
  exit 1
fi
echo "$scenario_count scenario(s) passed"
