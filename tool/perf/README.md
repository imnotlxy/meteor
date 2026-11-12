# Timeline frame timing and memory

Tools to measure how smoothly the chat timeline renders: a seeded homeserver, an
integration test that drives the app through a fixed set of scenarios in a
`--profile` build while recording timeline traces, and a script that turns the
traces into tables. They were written for issue #170 and are meant for
comparing two branches on the same machine, not for absolute numbers. The
same setup also runs the memory soak scenarios from issue #226; see
[Memory](#memory).

| File | Role |
|---|---|
| `seed.py` | Creates the test rooms on a homeserver and writes `perf.json` |
| `hs-data.sh` | Saves or restores the homeserver's database |
| `run.sh` | Prepares the app's data, then runs measurements on Linux or macOS |
| `timeline_perf_test.dart` | The frame timing scenarios (an `integration_test`, run by `flutter drive`) |
| `mem_test.dart` | The memory scenarios (Linux only) |
| `perf_app.dart` | Helpers both tests share: the snapshot, the window, finding rooms |
| `perf_driver.dart` | Writes a `TimelineSummary` per scenario, and `metrics.json` |
| `analyze.py` | Median tables, branch comparisons, slow-frame breakdowns and memory tables |
| `g6/` | The comparison of two stacks built on this, with its raw results; see [its README](g6/README.md) |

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

  The session also needs a notification server
  (`org.freedesktop.Notifications` on its D-Bus session bus), which a bare
  sway session does not have. New messages raise notifications, and when one
  fails, so does the test.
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
| `open_image` | Opens an image of "Perf media" in the gallery and closes it again, six times: the image grows out of its thumbnail and shrinks back into it. |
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
- **macOS:** the runner gets a `cc.lxy.meteor/perf_window` method channel. It is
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

## Memory

`mem_test.dart` repeats one interaction N times and samples the app's memory
every EVERY iterations. It answers one question: does something grow with the
number of iterations? Absolute numbers depend on the machine, the GPU driver
and the Flutter version.

### Setup

The memory scenarios need 24 more rooms. Seed with `--mem-rooms`, then save
and prepare as usual:

```sh
tool/perf/seed.py http://localhost:PORT "$PERF_WORK" --mem-rooms
tool/perf/hs-data.sh save PORT "$PERF_HS_DATA" "$PERF_WORK/hs-seeded"
tool/perf/run.sh linux prepare
```

The extra rooms are newer than the perf rooms and push them down the room list,
so keep a separate `PERF_WORK` for memory runs if you also compare frame timings
with older results.

To also sample the Rust and SQLite heaps, build the hub with its `memdebug`
cargo feature. Flutter's build hooks do not see the shell's environment, so the
feature is passed as a [user-define](https://pub.dev/packages/hooks) in the
checkout's `pubspec.yaml`, which `hook/build.dart` hands to cargo. Add it to
the `meteor` defines already there:

```yaml
hooks:
  user_defines:
    meteor:
      cargo_features: [memdebug]
```

Do not commit it. The next `flutter` build picks the change up and rebuilds
the hub. With the feature, the hub counts every Rust allocation in its global
allocator and exports `meteor_debug_rust_heap_bytes` and
`meteor_debug_sqlite_heap_bytes`. Without it, none of this is compiled in, and
the test records the two values as missing.

### Running

```sh
tool/perf/run.sh linux mem SCENARIO NAME [N] [EVERY]
tool/perf/run.sh linux mem cycle cycle-main 30 3
```

Like `measure`, this restores both snapshots first. It writes
`PERF_WORK/out/NAME/metrics.json` and `drive.log`, then prints the table.
The samples are also printed to `drive.log` as `MEMSAMPLE` lines while the
test runs.

Without N and EVERY, each scenario uses the defaults in the table below, which
finish in about ten minutes at most. `perf_driver.dart` gives up after 20
minutes, so a larger N must stay below that: the table lists how long one
iteration takes, and each sample adds about 2 s. Building, starting the app
and the first sample take under a minute more.

Unlike `measure`, `mem` does not pass `--endless-trace-buffer`: with it, the
engine keeps every trace event in native memory, which adds about 15 MB of
"other malloc" per `cycle` iteration and looks like a leak.

| Scenario | One iteration | Time | N / EVERY |
|---|---|---|---|
| `idle` | Waits 5 s on the room list. | 5 s | 100 / 10 |
| `enter_exit` | In a 600 px wide window (single pane), opens "Perf room" and goes back to the room list. | 1.5 s | 200 / 25 |
| `enter_exit_two_pane` | Opens "Perf room", then "Mem room 01", in the two-pane layout. | 1.5 s | 200 / 25 |
| `cycle` | Opens all 24 "Mem room" rooms and the three perf rooms in turn (27 rooms). | 13 s | 40 / 5 |
| `incoming` | `tpl2` sends 20 messages, one every 66 ms, into the open "Perf room" (phase `receiving`). After the last iteration, opens 11 small rooms so the hub drops the big timelines, and samples once more (phase `after evict`). | 1.5 s | 200 / 25 |
| `paginate` | Loads the whole history of the three perf rooms by flinging toward older messages (phase `loaded`), then opens 11 small rooms (phase `after evict`). Samples every iteration. | 60 s | 8 / – |
| `scroll` | After loading all of "Perf room" once (sample `0 loaded`), flings six times toward older messages and six times back (phase `scrolling`). | 6.5 s | 80 / 10 |
| `gallery` | In "Perf media", opens an image in the viewer, pages through three more and closes it; every fourth iteration also scrolls the timeline. | 3 s | 160 / 20 |
| `video` | Opens a video message's player page, plays it for 3 s and closes it. | 3.5 s | 120 / 15 |
| `voice` | Plays and pauses a voice message in "Perf room"; every tenth iteration leaves the room and comes back. | 2 s | 200 / 25 |
| `pages` | Pushes the settings page and the room details page over the chat and pops them. | 2.5 s | 200 / 25 |
| `panes` | Resizes the window to single pane (600 px) and back to two-pane. | 1 s | 200 / 25 |
| `relogin` | Opens "Perf room" and "Perf media", signs out (phase `logged out`), signs in again (phase `logged in`). Samples every iteration. | 14 s | 40 / – |

The times are from a Linux machine with a GPU, without the samples.

### Columns

Before each sample the test waits 1.5 s, runs two full Dart garbage
collections through the VM service and calls `malloc_trim(0)`.

| Column | Source |
|---|---|
| `i` | The iteration, plus the phase for scenarios that sample twice per iteration. |
| Dart heap | Dart objects that are alive (`MemoryUsage.heapUsage`). |
| Dart ext | Native memory held by Dart objects, such as decoded images and FFI buffers (`externalUsage`). |
| ImageCache | Bytes of decoded images in Flutter's `imageCache`. Its default limit is 100 MB. |
| malloc | Everything allocated with glibc malloc in the process (`mallinfo2`: `uordblks + hblkhd`). |
| Rust | The hub's Rust heap, including its dependencies (`memdebug` only). Part of malloc. |
| SQLite | SQLite's own counter (`sqlite3_memory_used`) for every store (`memdebug` only). Part of malloc. |
| other malloc | malloc − Rust − SQLite: the Flutter engine, GTK, GStreamer and other C/C++ code. |
| RSS | Resident memory of the process (`VmRSS`), including the Dart heap, GPU driver mappings and code. |
| threads | Threads in the process. |

`tool/perf/analyze.py mem RUN_DIR` prints at most 12 samples spread over the
run (`--rows N` for more, `--markdown` for a PR). In scenarios with phases,
every sample except the baseline (`0`, taken before the first iteration) has
one, and `--phase "logged out"` keeps only the baseline and that phase. The
growth row needs a single phase in the second half of the run, so pass
`--phase` for those scenarios (`--phase receiving` for `incoming`).

### Linear or one-off growth

The last row of the table is the growth per iteration over the second half of
the run, from a least-squares fit, in KB (threads: count).

- **One-off:** a value jumps during the first samples and then stays within
  its noise. Caches filling up to their limit (ImageCache, the hub's image
  buffers in Dart ext, SQLite's page caches, one per connection), thread pools
  starting and the first sync all look like this. The growth row is then
  close to zero relative to the noise between neighbouring samples.
- **Linear:** the value keeps rising by about the same amount per sample all
  the way to the end, and the growth row stays the same when N is doubled.
  That is a leak, at that many bytes per iteration.

To tell them apart:

1. Run long enough for at least five samples after the value has stopped
   jumping, then compare the growth row with the sample-to-sample noise.
2. If it is unclear, run again with twice the N. A one-off step gives the same
   end value; a leak doubles its total growth.
3. Find the owner by column. Growth in Dart heap or Dart ext is on the Dart
   side; Rust or SQLite is in the Rust crates; other malloc with flat
   Rust and SQLite is the engine or embedder. RSS alone also moves with glibc's
   arenas and the GPU driver, so do not judge by RSS only.

malloc and RSS fluctuate by several MB between samples; Dart heap and Rust are
stable to a few KB once nothing changes.

## Cleaning up

- `PERF_WORK` holds about 0.7 GB per snapshot (the seeded one plus one per
  prepared platform) and about 140 MB per run.
- On macOS, the app's container keeps `meteor-perf-snapshot` next to its data
  directory.
- `PERF_MAC_DIR` keeps `build/` and `target/` for fast rebuilds. Delete them
  when you are done.
