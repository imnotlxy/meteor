#!/usr/bin/env bash
# Runs the end-to-end scenarios whose file name contains the optional filter
# with the app on a Windows machine, one after another, and the homeservers
# here, see docs/testing.md:
#
#   E2E_WINDOWS           ssh destination of the Windows machine, whose shell
#                         is Git Bash with flutter and cargo on the PATH
#   E2E_WINDOWS_CHECKOUT  its copy of this checkout, as a Git Bash path
#
# The homeservers listen on 127.0.0.1 here and the app reaches them on
# 127.0.0.1 there, through the ssh connection of tool/e2e/windows/launcher.dart.
# That connection also holds tool/e2e/windows/hold.ps1 there, so that only one
# run at a time uses the console of the user it logs in as.
#
# The copy gets this checkout's files (tool/e2e/windows/sync.sh), then builds
# the app and meteor-headless where it builds them otherwise. Each scenario
# runs with a
# Windows user profile of its own under build/e2e/windows there, which only
# this script creates and removes. Screenshots and logs end up in E2E_OUT, by
# default a new directory under build/e2e, laid out as with run.sh.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
cd "$repo"
filter=${1:-}

for setting in E2E_WINDOWS E2E_WINDOWS_CHECKOUT; do
  [ -n "${!setting:-}" ] || {
    echo "$setting is not set; see docs/testing.md" >&2
    exit 1
  }
done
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

windows() {
  ssh -q -o BatchMode=yes "$E2E_WINDOWS" "$@"
}
checkout=$(printf %q "$E2E_WINDOWS_CHECKOUT")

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

on_windows() {
  windows "cd $checkout && tool/e2e/windows/scenario.sh $*" </dev/null
}
# A scenario cut short leaves nothing running or stored on the Windows
# machine.
current=

work=$(mktemp -d)
mkfifo "$work/tunnel" "$work/launcher"
control=$work/ssh

# The ssh connection that the homeservers are reached through and that holds
# the lock there, from before the copy until the cleanup is over. It ends
# when its input does, which is when this script closes it last, or exits.
# Its input reaches it through cat, a Git Bash process, which ends with the
# session even when this end disappears without a word, while PowerShell
# would outlive it; cat in turn has to go once PowerShell gave up.
hold="powershell -NoProfile -NonInteractive -EncodedCommand $(
  iconv -f UTF-8 -t UTF-16LE tool/e2e/windows/hold.ps1 | base64 -w 0
) < <(cat); status=\$?; kill \$! 2>/dev/null; exit \$status"
exec {tunnel}> >(exec ssh -q -o BatchMode=yes -M -S "$control" "$E2E_WINDOWS" "$hold" \
  >"$work/tunnel" 2>>"$E2E_OUT/tunnel.log" 9<&-)
tunnel_pid=$!
# Kept open, as ssh would end on writing to a pipe no one reads.
exec {tunnel_output}<"$work/tunnel"
read -r ready <&"$tunnel_output" || ready=
if [ "${ready%$'\r'}" != ready ]; then
  exec {tunnel}>&-
  status=0
  wait "$tunnel_pid" || status=$?
  rm -rf "$work"
  if [ "$status" = 75 ]; then
    echo "another end-to-end run is using $E2E_WINDOWS" >&2
  else
    echo "ssh to $E2E_WINDOWS ended with $status, see $E2E_OUT/tunnel.log" >&2
  fi
  exit 1
fi

# The launcher lives in a PID namespace of its own, so that it and the
# homeservers it started die with this script, however it ends. It ends by
# itself once its standard input closes.
secret=$(head -c 24 /dev/urandom | base64 | tr '+/' '-_')
exec {launcher}> >(exec bwrap --die-with-parent --unshare-pid --dev-bind / / --proc /proc \
  dart tool/e2e/windows/launcher.dart "$control" "$secret" "$continuwuity" \
  "$work" "$E2E_OUT" >"$work/launcher" 2>>"$E2E_OUT/launcher.log" 9<&- {tunnel}>&- {tunnel_output}<&-)
launcher_pid=$!
trap '[ -z "$current" ] || { on_windows stop "$current"; on_windows remove "$current"; }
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
tool/e2e/windows/sync.sh "$E2E_WINDOWS_CHECKOUT" build/e2e/scenarios.dart -- \
  ssh -q -o BatchMode=yes "$E2E_WINDOWS"

echo "building, see $E2E_OUT/build.log"
windows "cd $checkout && tool/e2e/windows/build.sh" </dev/null >"$E2E_OUT/build.log" 2>&1 || {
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
  timeout --foreground 30m ssh -q -o BatchMode=yes "$E2E_WINDOWS" \
    "cd $checkout && tool/e2e/windows/scenario.sh run $scenario $homeservers" \
    </dev/null 9<&- | tee "$E2E_OUT/$scenario/app.log" || status=$?
  on_windows stop "$scenario"
  on_windows collect "$scenario" | tar --extract --directory "$E2E_OUT/$scenario"
  on_windows remove "$scenario"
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
