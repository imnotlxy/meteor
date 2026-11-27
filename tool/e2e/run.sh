#!/usr/bin/env bash
# Runs the end-to-end scenarios in integration_test/ whose file name contains
# the optional filter, spread over E2E_JOBS sessions at once. Each session is
# a bubblewrap sandbox with its own PID and network namespaces and its own
# /tmp. The kernel tears all of that down when the sandbox ends or this script
# dies, however it dies, so no trap has to clean up. Screenshots and logs end
# up in E2E_OUT, by default a new directory under build/e2e. A second run in
# the same checkout fails at once, because runs share .dart_tool and the build
# directory.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
cd "$repo"
export E2E_FILTER=${1:-}

for tool in bwrap flock sway dbus-run-session dbus-monitor curl; do
  command -v "$tool" >/dev/null || {
    echo "$tool not found; see docs/testing.md" >&2
    exit 1
  }
done

# The lock is on the checkout itself because `flutter clean` can delete any
# lock file inside it while a run holds that file. Only this script holds it:
# a daemon such as sccache would inherit it and keep it past the end of the
# run, and a sandbox still being torn down would turn away the next run.
exec 9<"$repo"
flock --nonblock 9 || {
  echo "another end-to-end run is using $repo" >&2
  exit 1
}

mkdir -p build/e2e
durations=build/e2e/durations.tsv
touch "$durations"

# Longest first, so that no long scenario starts last and runs on alone. One
# without a recorded time counts as the longest, as nothing says it is short.
# The sort is stable, so without any record this is file name order.
longest_first() {
  awk -F '\t' -v OFS='\t' '
    FILENAME == ARGV[1] { seconds[$2] = $1; next }
    { print ($0 in seconds ? seconds[$0] : 999999), $0 }
  ' "$durations" - | sort --stable --numeric-sort --reverse --key=1,1 | cut -f 2
}

scenarios=$(
  for scenario_file in integration_test/*_test.dart; do
    scenario=$(basename "$scenario_file" _test.dart)
    [[ $scenario != *"$E2E_FILTER"* ]] || echo "$scenario"
  done | longest_first
)
if [ -z "$scenarios" ]; then
  echo "no scenario matches \"$E2E_FILTER\"" >&2
  exit 1
fi
scenario_count=$(wc -l <<<"$scenarios")

# Two sessions for every five cores and 4 GiB of free memory for each: a
# session peaks at about 2 GiB, and on 20 cores more than 8 sessions hardly
# shortened a run.
default_jobs() {
  local by_cores by_memory
  by_cores=$(($(nproc) * 2 / 5))
  by_memory=$(($(awk '/^MemAvailable:/ { print int($2 / 1048576) }' /proc/meminfo) / 4))
  echo $((by_cores < by_memory ? by_cores : by_memory))
}

jobs=${E2E_JOBS:-$(default_jobs)}
[[ $jobs =~ ^[0-9]+$ ]] || {
  echo "E2E_JOBS must be a number, not \"$jobs\"" >&2
  exit 1
}
jobs=$((10#$jobs))
jobs=$((jobs < 1 ? 1 : jobs))
jobs=$((jobs < scenario_count ? jobs : scenario_count))
export E2E_JOBS=$jobs

if [ -z "${E2E_OUT:-}" ]; then
  E2E_OUT=$(mktemp -d "build/e2e/$(date +%Y%m%d-%H%M%S).XXXXXX")
fi
mkdir -p "$E2E_OUT"
E2E_OUT=$(cd "$E2E_OUT" && pwd)
export E2E_OUT

# What needs the network happens here, because the sandbox has none.
{
  METEOR_E2E_CONTINUWUITY=$(tool/e2e/homeservers/continuwuity.sh)
  flutter pub get >/dev/null
  # One app for every scenario, so that a scenario only starts it.
  entry=build/e2e/scenarios.dart
  tool/e2e/entry.sh >"$entry"
  # Results go to run.sh through the exit status, not to a native test runner.
  flutter build linux --debug --no-pub --target "$entry" \
    --dart-define=INTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false \
    >"$E2E_OUT/build.log" 2>&1 || {
    echo "the build failed, see $E2E_OUT/build.log" >&2
    exit 1
  }
  app=$(sed -n 's/.*Built \(build\/linux\/.*\/bundle\/[^ ]*\).*/\1/p' "$E2E_OUT/build.log")
  [ -n "$app" ] || {
    echo "the build named no app, see $E2E_OUT/build.log" >&2
    exit 1
  }
  METEOR_E2E_APP=$repo/$app
  target=$(cargo metadata --no-deps --format-version 1 |
    sed -n 's/.*"target_directory":"\([^"]*\)".*/\1/p')
  if [ -z "${METEOR_E2E_HEADLESS:-}" ]; then
    cargo build -p headless --bin meteor-headless >>"$E2E_OUT/build.log" 2>&1 || {
      echo "the build failed, see $E2E_OUT/build.log" >&2
      exit 1
    }
    METEOR_E2E_HEADLESS=$target/debug/meteor-headless
  fi
  if [ -z "${METEOR_E2E_UNIFIEDPUSH:-}" ]; then
    cargo build -p unifiedpush-helper --bin meteor-unifiedpush \
      >>"$E2E_OUT/build.log" 2>&1 || {
      echo "the build failed, see $E2E_OUT/build.log" >&2
      exit 1
    }
    METEOR_E2E_UNIFIEDPUSH=$target/debug/meteor-unifiedpush
  fi
} 9<&-
export METEOR_E2E_APP METEOR_E2E_CONTINUWUITY METEOR_E2E_HEADLESS \
  METEOR_E2E_UNIFIEDPUSH

# What the sessions share. A reused E2E_OUT must not bring back the state of
# an earlier run.
export E2E_RUN_STATE=$E2E_OUT/.run
rm -rf "$E2E_RUN_STATE"
mkdir -p "$E2E_RUN_STATE/claimed" "$E2E_RUN_STATE/results"
echo "$scenarios" >"$E2E_RUN_STATE/scenarios"

# Scenarios only read the checkout, so sessions running at once share it.
# The binds come after the tmpfs so that they stay visible if they are in /tmp.
# The D-Bus daemon and what it activates are noisy, so only session.sh gets
# the terminal, as file descriptor 3.
sessions=()
for ((session = 1; session <= jobs; session++)); do
  session_out=$E2E_OUT
  [ "$jobs" = 1 ] || session_out=$E2E_OUT/session-$session
  mkdir -p "$session_out"
  bwrap \
    --die-with-parent --new-session --unshare-pid --unshare-net \
    --dev-bind / / --proc /proc --tmpfs /tmp \
    --ro-bind "$repo" "$repo" --bind "$E2E_OUT" "$E2E_OUT" \
    --setenv TMPDIR /tmp --setenv E2E_SESSION_OUT "$session_out" \
    bash -c 'exec dbus-run-session --config-file=tool/e2e/session-bus.conf \
      -- tool/e2e/session.sh \
      3>&1 >"$E2E_SESSION_OUT/session.log" 2>&1' 9<&- &
  sessions+=($!)
done
for session in "${sessions[@]}"; do
  wait "$session" || true
done

failed=()
unfinished=()
repeated=()
new_durations=$(mktemp "$durations.XXXXXX")
while read -r scenario; do
  result=$E2E_RUN_STATE/results/$scenario
  if [ ! -s "$result" ]; then
    unfinished+=("$scenario")
    continue
  fi
  # Runs of one scenario share its output directory, so none of them counts.
  if [ "$(wc -l <"$result")" != 1 ]; then
    repeated+=("$scenario")
    continue
  fi
  read -r status seconds <"$result"
  [ "$status" = 0 ] || failed+=("$scenario")
  printf '%s\t%s\n' "$seconds" "$scenario" >>"$new_durations"
done <<<"$scenarios"
awk -F '\t' 'NR == FNR { fresh[$2]; print; next } !($2 in fresh)' \
  "$new_durations" "$durations" >"$new_durations.merged"
mv "$new_durations.merged" "$durations"
rm "$new_durations"

echo "output: $E2E_OUT"
if [ ${#unfinished[@]} != 0 ]; then
  echo "a session died, unfinished: ${unfinished[*]}" >&2
fi
if [ ${#repeated[@]} != 0 ]; then
  echo "ran more than once: ${repeated[*]}" >&2
fi
if [ ${#failed[@]} != 0 ]; then
  echo "failed: ${failed[*]}" >&2
fi
if [ ${#failed[@]} != 0 ] || [ ${#unfinished[@]} != 0 ] || [ ${#repeated[@]} != 0 ]; then
  exit 1
fi
echo "$scenario_count scenario(s) passed"
