#!/usr/bin/env bash
# The part of run.sh inside a sandbox: starts a headless sway on the session's
# own D-Bus and runs one `flutter test` per scenario file, taking the next
# scenario no other session has taken until none is left. That way a session
# that gets slow or dies leaves its share to the others.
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
# Without a display every scenario left would fail, and quickly, so a session
# that lost sway ends and leaves them to the other sessions.
(
  WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman \
    sway -c "/tmp/sway.conf" >"$E2E_SESSION_OUT/sway.log" 2>&1 || true
  kill $$
) &
# sway only writes to the pipe once it is up; if it dies first, nobody does.
if ! timeout 60 sh -c "read _ <'$sway_ready'"; then
  echo "sway did not start, see $E2E_SESSION_OUT/sway.log" >&2
  exit 1
fi
WAYLAND_DISPLAY=$(sed -n 's/^WAYLAND_DISPLAY=//p' "$sway_env")
SWAYSOCK=$(sed -n 's/^SWAYSOCK=//p' "$sway_env")
export WAYLAND_DISPLAY SWAYSOCK GDK_BACKEND=wayland
# A second screen to move the focus to, see MeteorApp.loseWindowFocus.
swaymsg create_output >/dev/null
# Scenarios find widgets by their English labels.
export LANG=C.UTF-8 LANGUAGE=en

# Sessions running at once would interleave their output on the terminal.
if [ "$E2E_JOBS" = 1 ]; then
  exec 4>&1
else
  exec 4>/dev/null
fi

mapfile -t scenarios <"$E2E_RUN_STATE/scenarios"
for scenario in "${scenarios[@]}"; do
  # O_EXCL has exactly one winner, in whichever session. mkdir need not: the
  # one of uutils looks for the name before making it, and of sessions racing
  # for a name several can succeed.
  (set -o noclobber && : >"$E2E_RUN_STATE/claimed/$scenario") 2>/dev/null || continue
  scenario_out=$E2E_OUT/$scenario
  mkdir -p "$scenario_out"
  work_dir=/tmp/$scenario
  mkdir -p "$work_dir"
  echo "== $scenario"
  # A scenario that failed without its window focused must not pass that on.
  swaymsg focus output HEADLESS-1 >/dev/null
  started=$SECONDS
  status=0
  # The time limit only guards against a hang, including a first cold build.
  METEOR_E2E_WORK_DIR=$work_dir METEOR_E2E_OUTPUT_DIR=$scenario_out \
    XDG_DATA_HOME=$work_dir/data \
    timeout --foreground 30m flutter test --no-pub -d linux \
    "integration_test/${scenario}_test.dart" \
    2>&1 | tee "$scenario_out/app.log" >&4 || status=$?
  # Appended so that run.sh sees a scenario that ran twice.
  echo "$status $((SECONDS - started))" >>"$E2E_RUN_STATE/results/$scenario"
  [ "$E2E_JOBS" = 1 ] || {
    [ "$status" = 0 ] && echo "ok $scenario" || echo "FAILED $scenario"
  }
done
