#!/bin/bash
# Usage: tool/perf/run.sh prepare
#        tool/perf/run.sh measure NAME [RUNS]
#        tool/perf/run.sh mem SCENARIO NAME [N] [EVERY]
# Runs tool/perf/timeline_perf_test.dart (or mem_test.dart) of the checkout this script lives in with
# `flutter drive --profile`.
#   prepare  restores the freshly seeded homeserver, signs the app in, opens each perf room once and saves the
#            homeserver and app data as the snapshot pair.
#   measure  restores that pair before every run, so all runs start from the same state, and writes the results
#            to $PERF_WORK/out/NAME (or NAME-r1 .. NAME-rRUNS).
#   mem      restores that pair, runs one memory scenario N times with a sample every EVERY iterations (the
#            defaults depend on the scenario, see mem_test.dart) and writes the samples to
#            $PERF_WORK/out/NAME/metrics.json.
# Environment (see tool/perf/README.md):
#   PERF_WORK      directory with perf.json and hs-seeded/ from seeding (default: build/perf in this checkout)
#   PERF_HS_DATA   the homeserver's data directory (required)
#   HS_PID_FILE    passed on to hs-data.sh
#   PERF_SCENARIOS comma-separated scenario keys to measure (default: all)
# Run inside a sway session (WAYLAND_DISPLAY and SWAYSOCK set); the app's data lives in
# $PERF_WORK/linux/xdg-data, never in the user's own profile.
set -euo pipefail
action=${1:?prepare, measure or mem}
repo=$(cd "$(dirname "$0")/../.." && pwd)
tool=$repo/tool/perf
work=$(realpath -m "${PERF_WORK:-$repo/build/perf}")
hs_data=${PERF_HS_DATA:?set PERF_HS_DATA to the homeserver data directory}
config=$work/perf.json
[ -f "$config" ] || { echo "$config is missing; run tool/perf/seed.py first" >&2; exit 1; }
homeserver=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["PERF_HOMESERVER"])' "$config")
port=${homeserver##*:}
port=${port%%/*}
state=$work/linux
target=tool/perf/timeline_perf_test.dart
# The timeline scenarios record traces; a memory run must not, because the endless buffer keeps every event.
drive_flags=(--endless-trace-buffer)

drive() { # DATA_MODE SCENARIOS OUT LOG
  echo "flutter drive (PERF_DATA=$1, PERF_SCENARIOS=${2:-all}), log: $4"
  mkdir -p "$(dirname "$4")" "$state/xdg-data"
  (cd "$repo" && XDG_DATA_HOME=$state/xdg-data GDK_BACKEND=wayland PERF_OUT=$3 flutter drive --profile \
    "${drive_flags[@]}" -d linux --driver=tool/perf/perf_driver.dart --target=$target \
    --dart-define-from-file="$config" --dart-define=PERF_DATA="$1" --dart-define=PERF_SCENARIOS="$2") > "$4" 2>&1 &&
    grep -q 'All tests passed' "$4" || {
    tail -30 "$4" >&2
    exit 1
  }
}

case $action in
  prepare)
    [ -d "$work/hs-seeded" ] || { echo "$work/hs-seeded is missing; save it right after seeding" >&2; exit 1; }
    "$tool/hs-data.sh" restore "$port" "$hs_data" "$work/hs-seeded"
    drive login none "" "$state/prepare-login.log"
    "$tool/hs-data.sh" save "$port" "$hs_data" "$state/hs-snapshot"
    drive save none "" "$state/prepare-save.log"
    ;;
  measure)
    name=${2:?name}; runs=${3:-1}
    [ -d "$state/hs-snapshot" ] || { echo "no snapshot; run '$0 prepare' first" >&2; exit 1; }
    for run in $(seq "$runs"); do
      out=$work/out/$name
      [ "$runs" = 1 ] || out=$out-r$run
      rm -rf "$out"
      "$tool/hs-data.sh" restore "$port" "$hs_data" "$state/hs-snapshot"
      drive restore "${PERF_SCENARIOS:-}" "$out" "$out.log"
      mv "$out.log" "$out/drive.log"
      echo "results in $out"
    done
    ;;
  mem)
    scenario=${2:?scenario}; name=${3:?name}
    [ -d "$state/hs-snapshot" ] || { echo "no snapshot; run '$0 prepare' first" >&2; exit 1; }
    target=tool/perf/mem_test.dart
    drive_flags=(--dart-define=MEM_SCENARIO="$scenario")
    [ -z "${4:-}" ] || drive_flags+=(--dart-define=MEM_N="$4")
    [ -z "${5:-}" ] || drive_flags+=(--dart-define=MEM_EVERY="$5")
    out=$work/out/$name
    rm -rf "$out"
    "$tool/hs-data.sh" restore "$port" "$hs_data" "$state/hs-snapshot"
    drive restore "" "$out" "$out.log"
    mv "$out.log" "$out/drive.log"
    "$tool/analyze.py" mem "$out"
    ;;
  *) echo "unknown action $action" >&2; exit 2 ;;
esac
