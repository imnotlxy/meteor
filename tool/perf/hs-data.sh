#!/bin/bash
# Usage: hs-data.sh save|restore PORT DATA_DIR SNAPSHOT_DIR
# Stops the homeserver listening on PORT, copies DATA_DIR to SNAPSHOT_DIR (save) or replaces DATA_DIR with
# SNAPSHOT_DIR (restore), and starts the server again with the same command line, working directory and log.
# The server is stopped because its database cannot be copied consistently while it runs. It is found by its
# port so this works with any launcher (Linux only: uses ss and /proc). HS_PID_FILE, if set, receives the new
# pid, e.g. ~/matrix-dev/hs-NAME/pid so that `mt-hs down NAME` still stops it.
set -euo pipefail
mode=${1:?save or restore}; port=${2:?port}; data=${3:?data dir}; snapshot=${4:?snapshot dir}

listener() { ss -ltnpH "sport = :$port" | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2; }

pid=$(listener)
[ -n "$pid" ] || { echo "nothing listens on :$port" >&2; exit 1; }
mapfile -d '' command < /proc/$pid/cmdline
cwd=$(readlink /proc/$pid/cwd)
log=$(readlink /proc/$pid/fd/1)
[ -f "$log" ] || log=/dev/null
kill $pid
while kill -0 $pid 2>/dev/null; do sleep 0.2; done

case $mode in
  save) rm -rf "$snapshot"; cp -a "$data" "$snapshot" ;;
  restore) rm -rf "$data"; cp -a "$snapshot" "$data" ;;
  *) echo "unknown mode $mode" >&2; exit 2 ;;
esac

(cd "$cwd" && setsid -f "${command[@]}" >> "$log" 2>&1 < /dev/null)
for _ in $(seq 300); do
  curl -sf "http://localhost:$port/_matrix/client/versions" > /dev/null && break
  sleep 0.2
done
pid=$(listener)
[ -n "$pid" ] || { echo "the homeserver did not come back; see $log" >&2; exit 1; }
[ -z "${HS_PID_FILE:-}" ] || echo "$pid" > "$HS_PID_FILE"
echo "homeserver on :$port restarted as pid $pid"
