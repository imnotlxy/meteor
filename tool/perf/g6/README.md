# Comparing two stacks

What the comparison of the branch with the baseline ran on: start, idle, sending,
accounts, memory, and the measurements that say where a gap comes from. It builds
on [tool/perf](../README.md), whose prerequisites apply: a private homeserver, a
sway session on a real GPU, and a checkout of each side built in profile mode.

The Dart tests here are compiled in the checkout of the side being measured, so
they run on a baseline that doesn't have this directory.

## Setting up

```sh
export G6_WORK=~/g6                  # builds, snapshots, results
export G6_MAIN_REPO=~/meteor-main G6_NEXT_REPO=~/meteor-next
export PERF_HS_DATA=... HS_PID_FILE=...          # the homeserver of the rooms, PERF_PORT
export MEM_HS_DATA=... MEM_HS_PID_FILE=...       # the homeserver of the memory runs, MEM_PORT
export G6_SESSION_ENV="<files setting WAYLAND_DISPLAY and the like>"
```

Each side needs its profile bundle of the app in `$G6_WORK/bundle/<main|next>`, and its
data prepared with `run.sh linux prepare` of tool/perf, with `PERF_WORK` set to
`$G6_WORK/<main|next>` and, for the memory runs, `$G6_WORK/mem-<main|next>`.
`perf-proxy.json` next to `perf.json` is that file with the homeserver on
`PROXY_PORT` (`MEM_PROXY_PORT` for the memory data). `notifyd.py` answers for the
notification service of a session that has none.

## Measuring

Every script alternates the sides and restores both the homeserver and the app's
data before a measured block. Results go to `$G6_WORK/out-g6` and `$G6_WORK/out-ev`.

| Script | Measures |
|---|---|
| `batch.sh [rounds]` | Cold and warm start to the room list, idle wakes, CPU and memory, send to echo |
| `timeline.sh [scenarios] [label] [rounds]` | Opening rooms and scrolling, tool/perf's own scenarios |
| `accounts.sh` | Three accounts: memory and wakes |
| `memory.sh` | Memory after long use |
| `backfill.sh` | The search index backfill of an encrypted room a new device only has in the backup |
| `evidence.sh first\|jump\|direct [rounds]` | Behind the counting proxy: first screen, scrollback before and after a restart, requests and stored events |
| `start_stages.py` | Where start time goes: strace marks, then perf |
| `wakes.py <side> <xdg> <seconds>` | Wakes per 10 s from launch, per thread, to tell a burst from steady idle |
| `idle_io.sh` | Idle writes per file and syscall |
| `accounts_evidence.py` | Three accounts: memory per mapping, threads, fsync per store |
| `fsync_scroll.sh` | fsync during scrollback |
| `profile_scroll.sh <side> [seconds]` | perf during scrollback |
| `fsync_ab.sh` | Send to echo with and without durable commits; needs `fsync_switch.py` applied to `G6_NEXT_REPO` |
| `backfill_stages.sh` | Backfill per stage; needs `stage_timers.py` applied to `G6_MAIN_REPO_TIMED` and `G6_NEXT_REPO_TIMED` |
| `backfill_profile.sh` | One backfill under strace and perf, on those same checkouts |

`g6_open_test.dart` opens "Perf text" unless `--dart-define=G6_ROOM_NAME=<name>` and
`--dart-define=G6_ROOM_ID=<id>` name another room, and `--dart-define=G6_TAP_MARK=<file>`
has it write when it taps the room, to tell the requests of opening it from those before.
It taps the room as soon as the room list shows it, with what follows signing in still under
way. `firstMessageMs` and `screenFullMs` count the messages `NativeTimeline` reads, the first
and the twentieth; `firstBubbleMs` is when the first bubble is on screen, which can be later
than both.

`fsync_switch.py` and `stage_timers.py` change the product, so use throwaway
checkouts and don't commit the result.

## Reading the results

`report.py`, `evidence_report.py`, `jump_report.py`, `direct_report.py` and
`backfill_report.py` print tables from `$G6_RESULTS`, which is `$G6_WORK` unless
set. The numbers of the last comparison are in `results/`: `report.txt` is what
those scripts print for `raw.tar.xz`, the raw results with paths made neutral and
without the traces of tool/perf, which are too large to keep. To print them again:

```sh
mkdir /tmp/g6-raw && tar xJf tool/perf/g6/results/raw.tar.xz -C /tmp/g6-raw
cd tool/perf/g6 && G6_RESULTS=/tmp/g6-raw python3 report.py
```

`raw.tar.xz` holds `out-g6` and `out-ev` as the scripts wrote them, and `out-tl`,
the summaries and `metrics.json` of `timeline.sh` per side. Compare these numbers
only with others from the same machine.
