#!/usr/bin/env bash
# The part of run.sh inside the sandbox: starts a headless sway on the
# session's own D-Bus and runs one `flutter test` per scenario file.
set -euo pipefail
exec >&3 2>&3 3>&-

export XDG_RUNTIME_DIR=/tmp/runtime
mkdir -m 700 "$XDG_RUNTIME_DIR"

sway_env=/tmp/sway.env
sway_ready=/tmp/sway-ready
mkfifo "$sway_ready"
cat >"/tmp/sway.conf" <<CONF
output HEADLESS-1 resolution 1280x720 scale 1
output HEADLESS-2 resolution 1280x720 scale 1
default_border none
exec sh -c 'env >"$sway_env"; echo >"$sway_ready"'
CONF
WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman \
  sway -c "/tmp/sway.conf" >"$E2E_OUT/sway.log" 2>&1 &
# sway only writes to the pipe once it is up; if it dies first, nobody does.
if ! timeout 60 sh -c "read _ <'$sway_ready'"; then
  echo "sway did not start, see $E2E_OUT/sway.log" >&2
  exit 1
fi
WAYLAND_DISPLAY=$(sed -n 's/^WAYLAND_DISPLAY=//p' "$sway_env")
SWAYSOCK=$(sed -n 's/^SWAYSOCK=//p' "$sway_env")
export WAYLAND_DISPLAY SWAYSOCK GDK_BACKEND=wayland
# A second screen to move the focus to, see MeteorApp.loseWindowFocus.
swaymsg create_output >/dev/null
# Scenarios find widgets by their English labels.
export LANG=C.UTF-8 LANGUAGE=en

failed=()
ran=0
for scenario_file in integration_test/*_test.dart; do
  scenario=$(basename "$scenario_file" _test.dart)
  [[ $scenario == *"$E2E_FILTER"* ]] || continue
  ran=$((ran + 1))
  scenario_out=$E2E_OUT/$scenario
  mkdir -p "$scenario_out"
  work_dir=/tmp/$scenario
  mkdir -p "$work_dir"
  echo "== $scenario"
  # A scenario that failed without its window focused must not pass that on.
  swaymsg focus output HEADLESS-1 >/dev/null
  # The time limit only guards against a hang, including a first cold build.
  if ! METEOR_E2E_WORK_DIR=$work_dir METEOR_E2E_OUTPUT_DIR=$scenario_out \
    XDG_DATA_HOME=$work_dir/data \
    timeout --foreground 30m flutter test --no-pub -d linux "$scenario_file" \
    2>&1 | tee "$scenario_out/app.log"; then
    failed+=("$scenario")
  fi
done

if [ "$ran" = 0 ]; then
  echo "no scenario matches \"$E2E_FILTER\"" >&2
  exit 1
fi
echo "output: $E2E_OUT"
if [ ${#failed[@]} != 0 ]; then
  echo "failed: ${failed[*]}" >&2
  exit 1
fi
echo "$ran scenario(s) passed"
