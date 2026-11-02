# Timeline frame timing

Tools to measure how smoothly the chat timeline renders: a seeded homeserver, an
integration test that drives the app through a fixed set of scenarios in a
`--profile` build while recording timeline traces, and a script that turns the
traces into tables. They were written for issue #170 and are meant for
comparing two branches on the same machine, not for absolute numbers.

| File | Role |
|---|---|
| `seed.py` | Creates the three test rooms on a homeserver and writes `perf.json` |
| `hs-data.sh` | Saves or restores the homeserver's database |
| `run.sh` | Prepares the app's data, then runs measurements on Linux or macOS |
| `timeline_perf_test.dart` | The scenarios (an `integration_test`, run by `flutter drive`) |
| `perf_driver.dart` | Writes a `TimelineSummary` per scenario |
| `analyze.py` | Median tables, branch comparisons and slow-frame breakdowns |

The Dart files live here rather than in `integration_test/` because they need a
seeded server and produce numbers rather than pass/fail results: `flutter test`
only runs `test/`, so it never picks them up, and release builds only compile
what `lib/main.dart` reaches.

## Prerequisites

- **A homeserver you can stop and restart.** Every run restores the server's
  database, so it must be a private instance on this machine; `hs-data.sh`
  finds it by its port and restarts it with the same command line. Its
  `server_name` must be `localhost`. The seeded accounts' passwords are their
  names plus `-pass`; missing accounts are registered with a registration token
  (`--registration-token`, default `meteor-dev`).

  With the mt kit's template servers this is:

  ```sh
  mt-hs up perf        # prints HS=http://localhost:PORT
  export PERF_HS_DATA=~/matrix-dev/hs-perf/data HS_PID_FILE=~/matrix-dev/hs-perf/pid
  ```

  `HS_PID_FILE` keeps `mt-hs down perf` working after the restarts.
- **Python 3 and ffmpeg** for seeding (the media is generated, not checked in).
- **Linux:** a sway session on a real GPU. Without a GPU, Flutter rasterizes on
  llvmpipe and the raster numbers mean nothing. The window is resized with
  `swaymsg`, so other compositors are not supported. With the mt kit:

  ```sh
  MT_GPU=1 session-start perf
  source /tmp/mt-perf-rt/env; source /tmp/mt-perf-rt/app-env
  ```

  `app-env` holds the NVIDIA EGL settings that a GPU session needs.
- **macOS:** a Mac you can reach over ssh, with Flutter, rustup (the arm64
  target) and the signing setup for `flutter build macos`. `run.sh` copies this
  checkout there with rsync and runs the build there. A reverse ssh tunnel
  makes the homeserver reachable on the Mac under the same URL.

  ```sh
  export PERF_MAC_HOST=user@mac PERF_MAC_DIR=src/meteor-perf
  export PERF_MAC_PATH='/opt/homebrew/opt/rustup/bin:$HOME/flutter/bin:'
  export PERF_MAC_KEYCHAIN_PASSWORD_FILE=~/mac-password   # optional, to unlock signing over ssh
  ```

All state goes into `PERF_WORK` (default `build/perf` in the checkout). Use the
same `PERF_WORK` when you compare checkouts.

## Seeding the data

```sh
tool/perf/seed.py http://localhost:PORT build/perf
tool/perf/hs-data.sh save PORT "$PERF_HS_DATA" build/perf/hs-seeded
```

This takes about two minutes. `seed.py` generates the same rooms on every
fresh server (fixed random seed), and its docstring describes their contents:

- **Perf room:** 3800 messages in four segments (mixed, text only, media heavy,
  mixed). It has replies, edits, redactions, about 8500 reactions and a few
  messages with 20–60 reactions each.
- **Perf text:** 600 text messages.
- **Perf media:** 300 media messages: images from 320×240 to 4000×3000,
  videos, files and voice messages.

`perf.json` holds the homeserver URL, the measuring account (`tpl1`), the
account that sends incoming messages (`tpl2`) and the room ids. It is passed to
the test with `--dart-define-from-file`.

## Preparing a platform

```sh
tool/perf/run.sh linux prepare     # or: macos
```

This step:

1. restores `hs-seeded`;
2. starts the app with an empty data directory and logs in with the password,
   from inside the app;
3. opens each perf room once;
4. saves the homeserver database as `PERF_WORK/<platform>/hs-snapshot`;
5. starts the app again, and the test copies the app's data directory to
   `<data dir>-perf-snapshot`.

The login and the copies happen inside the app process for two reasons:

- The test server only offers OAuth in the UI.
- macOS does not let an ssh session write the app's App Group container.

On Linux the data directory is under `PERF_WORK/linux/xdg-data`, so your own
Meteor profile is never touched. On macOS it is the app's real container, so
the measurements replace whatever account was signed in there. Prepare again
whenever the seeded data changes.

## Measuring

```sh
tool/perf/run.sh linux measure main 3
tool/perf/analyze.py table build/perf/out/main-r{1,2,3}
```

`measure NAME [RUNS]` restores both snapshots before every run, so all runs
start from the same state. Results go to `PERF_WORK/out/NAME` (or
`NAME-r1`…`NAME-rN`): a `.timeline.json` trace and a `.timeline_summary.json`
per scenario, plus `metrics.json` and the `flutter drive` log. A full run takes
about 3.5 minutes. To run only some scenarios, set
`PERF_SCENARIOS=resize,switch_rooms`.

### Comparing two branches

Check out both branches, for example as worktrees. Each must contain the same
`tool/perf`, so rebase older branches onto a main that has it. Alternate the
runs so slow drift on the machine affects both branches equally:

```sh
export PERF_WORK=~/perf-work    # shared: perf.json, snapshots, results
for r in 1 2 3; do
  ~/wt/main/tool/perf/run.sh linux measure main-r$r
  ~/wt/fix/tool/perf/run.sh linux measure fix-r$r
done
tool/perf/analyze.py table $PERF_WORK/out/main-r? --compare $PERF_WORK/out/fix-r? --markdown
```

Each cell then shows `main → fix`, using the median of each side's runs. Add
`--range` to see the min–max of the runs, and `--all-columns` for every
statistic.

## Scenarios

Every scenario runs in a 1280×720 window with the two-pane layout.

| Key | What it does |
|---|---|
| `open_room` | Taps "Perf room" in the room list. `metrics.json` records the time to the first chat frame and to an interactive (scrollable) timeline. |
| `scroll_mixed` | Drags the newest, mixed part of the timeline at a constant 1200 px/s for 8 s. |
| `fling_mixed` | Flings six times toward older messages, then six times back. |
| `paginate` | Flings toward older messages for 25 s, loading history all the way. `metrics.json` has the message count before and after. |
| `incoming_burst` | Stays at the bottom while `tpl2` sends 60 messages, one every 66 ms. |
| `reactions` | Adds 🦄 to the five newest messages, then removes it again. |
| `delete` | Sends six own messages, then deletes one every 700 ms, which plays the dissolve animation. |
| `scroll_text`, `fling_text` | The scroll and fling scenarios in "Perf text" (five flings each way). |
| `scroll_media`, `fling_media` | The same in "Perf media". |
| `switch_rooms` | Opens the three rooms in turn, seven times in all. `metrics.json` has the milliseconds until each one is interactive. |
| `resize` | Resizes the window from 1280 to 600 px wide and back in 40 px steps. This crosses the 840 px single/two-pane breakpoint both ways. |
| `snapshot` | Not traced. Times `NativeTimeline.readMessages` directly, cold (new decode cache) and warm. |

The rooms in the app's snapshot have been opened once. So `open_room` and
`switch_rooms` measure a returning user, whose event cache already holds the
newest messages.

### How the window is resized

The `resize` scenario resizes the real window, so the frames include the
platform's surface resize:

- **Linux:** `swaymsg` makes the window float and sets its size.
- **macOS:** the runner gets a `meteor/perf_window` method channel. It is
  compiled only when the Swift condition `METEOR_PERF` is set, and `run.sh`
  sets it through the `METEOR_PERF_SWIFT_CONDITION` build setting
  (`macos/Runner/Configs/Release.xcconfig`). Every other build leaves the
  setting empty, so no shipped app contains the channel.

The test also uses this to set the 1280×720 size at startup. A macOS window
starts at 800×600, which is below the two-pane breakpoint.

Overriding `tester.view.physicalSize` from Dart would avoid the platform code.
But it only changes the size the framework lays out at, while the surface
stays the same, and macOS would still need a real resize to reach two-pane at
startup. The build numbers would be comparable, but the raster numbers would
not.

## Reading the results

- **build** is the UI thread: build, layout and paint, measured per frame.
  **raster** is the raster thread, which turns the layer tree into GPU work.
  Either one over budget drops a frame.
- **p90 / p99** are the 90th and 99th percentile frame times, and **worst** is
  the slowest frame. Averages hide jank, so look at p99, worst and the counts.
- **>8.3** and **>16.7** count the frames over the 120 Hz and 60 Hz budgets
  (in ms).
- Both platforms trace a semantics phase (AT-SPI on Linux, the integration test
  binding on macOS), so absolute build times are a little higher than in normal
  use.

Noise from #170, three runs of the same build:

- `worst` usually differs by 1–5 ms between runs.
- The `>16.7` count differs by 0–2.
- On Linux, `resize` and `paginate` occasionally have a single outlier.

Treat only changes clearly outside that range as real. Run at least three
times, and compare medians.

On Linux, `resize` has high raster times on every branch. The surface is
reallocated on every step, and on this setup that is slow. Compare it between
branches, not across platforms.

### Finding what a slow frame does

```sh
tool/perf/analyze.py frames build/perf/out/main-r1/resize.timeline.json -n 5
```

This lists the slowest frames with their framework phases (BUILD, LAYOUT,
PAINT, FINALIZE TREE…). The `.timeline.json` files also open in Perfetto
(ui.perfetto.dev) or DevTools.

### Custom spans

When the phases are not specific enough, add temporary spans to the code you
suspect, measure, and remove them before committing. Never leave
instrumentation in `lib/`.

```dart
import 'dart:developer' as developer;

// A span around synchronous work:
final children = developer.Timeline.timeSync(
  'perf.materialize',
  () => _materializeChildren(...),
);

// An instant event with a value, such as how many rows were estimated in
// this frame:
developer.Timeline.instantSync('perf.estimates', arguments: {'n': '$count'});
```

Then pass the prefix to `frames`:

```sh
tool/perf/analyze.py frames OUT/switch_rooms.timeline.json --span perf.
```

Each slow frame then also lists the `perf.*` spans and instants inside it,
followed by the `perf.*` spans that ran outside any frame (for example in event
handlers). The `Dart` stream that the test records includes these events.

## Cleaning up

- `PERF_WORK` holds about 0.7 GB per snapshot (the seeded one plus one per
  prepared platform) and about 140 MB per run.
- On macOS, the app's container keeps `meteor-perf-snapshot` next to its data
  directory.
- `PERF_MAC_DIR` keeps `build/` and `target/` for fast rebuilds. Delete them
  when you are done.
