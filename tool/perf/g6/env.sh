# What the scripts here share. Source it, or let them source it.
G6=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
: "${G6_WORK:?a directory for the builds, snapshots and results}"
: "${G6_MAIN_REPO:?a checkout of the baseline, built in profile mode}"
: "${G6_NEXT_REPO:?a checkout of the branch, built in profile mode}"
: "${PERF_HS_DATA:?the data directory of the homeserver, see ../README.md}"
: "${HS_PID_FILE:?the pid file of that homeserver}"
: "${PERF_PORT:=8102}"
: "${MEM_PORT:=8100}"
: "${PROXY_PORT:=8488}"
: "${MEM_PROXY_PORT:=8489}"
# Sourced first, for the session's WAYLAND_DISPLAY and the like.
for session_file in ${G6_SESSION_ENV:-}; do
    source "$session_file"
done
T=$G6_WORK
repo_main=$G6_MAIN_REPO
repo_next=$G6_NEXT_REPO
# Checkouts with stage_timers.py applied, for backfill_stages.sh and backfill_profile.sh.
repo_main_timed=${G6_MAIN_REPO_TIMED:-$G6_MAIN_REPO}
repo_next_timed=${G6_NEXT_REPO_TIMED:-$G6_NEXT_REPO}
export G6_WORK PERF_HS_DATA HS_PID_FILE PERF_PORT repo_next
export G6_RESULTS=${G6_RESULTS:-$G6_WORK}
mkdir -p "$T/out-g6" "$T/out-ev"
