#!/usr/bin/env python3
"""Tables and frame breakdowns for the results of tool/perf/run.sh.

  analyze.py table RUN_DIR... [--compare RUN_DIR...] [--markdown] [--range] [--all-columns]
      One row per scenario with the median of each statistic over the given runs. With --compare, each cell
      shows "baseline → compared". --range adds the min-max over the runs, to judge the noise.
  analyze.py frames RUN_DIR/SCENARIO.timeline.json [-n N] [--span PREFIX]
      The N slowest frames (by build time) and the framework phases inside each, plus the custom timeline spans
      whose names start with PREFIX (see "Custom spans" in tool/perf/README.md).
  analyze.py mem RUN_DIR [--phase PHASE] [--rows N] [--markdown]
      The samples of a memory scenario (tool/perf/run.sh linux mem), at most N rows spread evenly over the run,
      and the growth per iteration over the second half of the run in KB (threads: count), from a least-squares
      fit. See "Memory" in tool/perf/README.md.

Times are in milliseconds. build is the UI thread (build, layout, paint), raster the raster thread.
">8.3" and ">16.7" count the frames over the 120 Hz and 60 Hz budgets.
"""
import argparse
import json
import os
import statistics
import sys
from collections import defaultdict

COLUMNS = ["frames", "build_avg", "build_p90", "build_p99", "build_worst", "build>8.3", "build>16.7",
           "raster_avg", "raster_p90", "raster_p99", "raster_worst", "raster>8.3", "raster>16.7"]
DEFAULT_COLUMNS = ["frames", "build_avg", "build_p99", "build_worst", "build>8.3", "build>16.7",
                   "raster_p99", "raster>16.7"]
COUNT_COLUMNS = {"frames", "build>8.3", "build>16.7", "raster>8.3", "raster>16.7"}
SUMMARY_SUFFIX = ".timeline_summary.json"
FRAMEWORK_PHASES = ("BUILD", "LAYOUT", "PAINT", "COMPOSITING", "SEMANTICS", "Animate", "POST_FRAME", "FINALIZE",
                    "Dart:")


def percentile(values, p):
    if not values:
        return 0.0
    values = sorted(values)
    return values[min(len(values) - 1, int(round(p / 100 * (len(values) - 1))))]


def frame_stats(values):
    return {"avg": statistics.mean(values) if values else 0.0, "p90": percentile(values, 90),
            "p99": percentile(values, 99), "worst": max(values, default=0.0),
            ">8.3": sum(v > 1000 / 120 for v in values), ">16.7": sum(v > 1000 / 60 for v in values)}


def scenario_stats(path):
    with open(path) as f:
        summary = json.load(f)
    build = [us / 1000 for us in summary["frame_build_times"]]
    raster = [us / 1000 for us in summary["frame_rasterizer_times"]]
    row = {"frames": len(build)}
    for thread, values in (("build", build), ("raster", raster)):
        for name, value in frame_stats(values).items():
            row[thread + name if name.startswith(">") else f"{thread}_{name}"] = value
    return row


def load_run(directory):
    files = sorted(f for f in os.listdir(directory) if f.endswith(SUMMARY_SUFFIX))
    return {f[: -len(SUMMARY_SUFFIX)]: scenario_stats(os.path.join(directory, f)) for f in files}


def medians(directories):
    runs = [load_run(d) for d in directories]
    scenarios = sorted({s for run in runs for s in run})
    table = {}
    for scenario in scenarios:
        rows = [run[scenario] for run in runs if scenario in run]
        table[scenario] = {c: (statistics.median(r[c] for r in rows), min(r[c] for r in rows),
                               max(r[c] for r in rows)) for c in COLUMNS}
    return table


def number(column, value):
    return f"{value:g}" if column in COUNT_COLUMNS else f"{value:.1f}"


def cell(column, values, show_range):
    median, low, high = values
    text = number(column, median)
    if show_range and low != high:
        text += f" ({number(column, low)}–{number(column, high)})"
    return text


def print_table(rows, columns, markdown):
    if markdown:
        print("| " + " | ".join(columns) + " |")
        print("|" + "---|" * len(columns))
        for row in rows:
            print("| " + " | ".join(row) + " |")
        return
    widths = [max(len(c), *(len(r[i]) for r in rows)) for i, c in enumerate(columns)]
    print("  ".join(c.rjust(w) if i else c.ljust(w) for i, (c, w) in enumerate(zip(columns, widths))))
    for row in rows:
        print("  ".join(v.rjust(w) if i else v.ljust(w) for i, (v, w) in enumerate(zip(row, widths))))


def metrics_lines(directories):
    lines = []
    for directory in directories:
        path = os.path.join(directory, "metrics.json")
        if not os.path.exists(path):
            continue
        with open(path) as f:
            metrics = json.load(f)
        parts = [f"{k}={v}" for k, v in metrics.items() if not k.startswith("snapshot_") or k == "snapshot_length"]
        for key in ("snapshot_cold_us", "snapshot_warm_us"):
            if metrics.get(key):
                parts.append(f"{key} median={statistics.median(metrics[key]):g}")
        lines.append(f"{os.path.basename(os.path.normpath(directory))}: " + ", ".join(parts))
    return lines


def table_command(args):
    columns = COLUMNS if args.all_columns else DEFAULT_COLUMNS
    base = medians(args.runs)
    compared = medians(args.compare) if args.compare else None
    rows = []
    for scenario, values in base.items():
        row = [scenario]
        for column in columns:
            text = cell(column, values[column], args.range)
            if compared is not None:
                other = compared.get(scenario)
                text += " → " + (cell(column, other[column], args.range) if other else "-")
            row.append(text)
        rows.append(row)
    print_table(rows, ["scenario", *columns], args.markdown)
    for line in metrics_lines(args.runs + (args.compare or [])):
        print(("- " if args.markdown else "") + line)


def spans_of(events):
    """Every complete span as (name, start, end, thread, args), pairing B/E events per thread."""
    spans = []
    open_spans = defaultdict(list)
    for event in sorted(events, key=lambda e: e.get("ts", 0)):
        phase = event.get("ph")
        thread = event.get("tid")
        if phase == "X":
            spans.append((event["name"], event["ts"], event["ts"] + event.get("dur", 0), thread,
                          event.get("args", {})))
        elif phase == "B":
            open_spans[thread].append(event)
        elif phase == "E" and open_spans[thread]:
            begin = open_spans[thread].pop()
            spans.append((begin["name"], begin["ts"], event["ts"], thread, begin.get("args", {})))
        elif phase in ("i", "I", "n"):
            spans.append((event["name"], event["ts"], event["ts"], thread, event.get("args", {})))
    return spans


def frames_command(args):
    with open(args.timeline) as f:
        spans = spans_of(json.load(f)["traceEvents"])
    frames = [s for s in spans if s[0] == "Animator::BeginFrame"]
    slowest = sorted(frames, key=lambda s: s[2] - s[1], reverse=True)[: args.n]
    prefixes = FRAMEWORK_PHASES + ((args.span,) if args.span else ())
    for frame in slowest:
        phases = defaultdict(float)
        instants = []
        for name, start, end, thread, span_args in spans:
            if thread != frame[3] or start < frame[1] or end > frame[2] or name == frame[0]:
                continue
            if args.span and name.startswith(args.span) and start == end:
                instants.append(f"{name}{span_args}")
            elif name.startswith(prefixes):
                phases[name] += (end - start) / 1000
        breakdown = "  ".join(f"{k}={v:.1f}" for k, v in sorted(phases.items(), key=lambda kv: -kv[1]) if v >= 0.1)
        print(f"frame {(frame[2] - frame[1]) / 1000:6.1f}  {breakdown}" + (f"  {' '.join(instants)}" if instants else ""))
    if args.span:
        outside = defaultdict(list)
        for name, start, end, thread, _ in spans:
            if name.startswith(args.span) and end > start and not any(
                    f[3] == thread and f[1] <= start <= f[2] for f in frames):
                outside[name].append((end - start) / 1000)
        for name, durations in outside.items():
            print(f"outside frames: {name} count={len(durations)} total={sum(durations):.1f} max={max(durations):.1f}")


MEM_COLUMNS = [  # (header, sample key); otherMalloc is computed
    ("Dart heap", "dartHeap"), ("Dart ext", "dartExternal"), ("ImageCache", "imageCache"), ("malloc", "malloc"),
    ("Rust", "rust"), ("SQLite", "sqlite"), ("other malloc", "otherMalloc"), ("RSS", "rss"), ("threads", "threads")]
MB = 1 << 20


def mem_value(sample, key):
    if key == "otherMalloc":
        if sample.get("rust") is None or sample.get("sqlite") is None:
            return None
        return sample["malloc"] - sample["rust"] - sample["sqlite"]
    return sample.get(key)


def mem_cell(key, value):
    if value is None:
        return "–"
    return f"{value:g}" if key == "threads" else f"{value / MB:.2f}"


def slope(points):
    """Least-squares slope of (x, y) points."""
    mean_x = statistics.mean(x for x, _ in points)
    mean_y = statistics.mean(y for _, y in points)
    spread = sum((x - mean_x) ** 2 for x, _ in points)
    return sum((x - mean_x) * (y - mean_y) for x, y in points) / spread if spread else 0.0


def positive_int(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError(f"{value} is not a positive number")
    return value


def mem_command(args):
    with open(os.path.join(args.run, "metrics.json")) as f:
        metrics = json.load(f)
    samples = metrics["samples"]
    if args.phase is not None:
        baseline, *rest = samples
        samples = [baseline, *(s for s in rest if s.get("phase") == args.phase)]
        if len(samples) == 1:
            phases = sorted({s["phase"] for s in rest if s.get("phase")})
            sys.exit(f"no samples with phase {args.phase!r}; the phases are: {', '.join(phases) or 'none'}")
    shown = samples
    if len(samples) > args.rows:
        step = (len(samples) - 1) / max(args.rows - 1, 1)
        shown = [samples[round(k * step)] for k in range(args.rows)]
    rows = [[f"{s['i']} {s['phase']}" if s.get("phase") else str(s["i"]),
             *(mem_cell(key, mem_value(s, key)) for _, key in MEM_COLUMNS)] for s in shown]
    headers = ["i", *(h if key == "threads" else f"{h} MB" for h, key in MEM_COLUMNS)]

    # The first samples include one-off growth (caches filling, thread pools starting), so the trend only uses
    # the second half of the run.
    last = max(s["i"] for s in samples)
    tail = [s for s in samples if s["i"] >= last / 2]
    if len({s.get("phase") for s in tail}) > 1:
        print(f"{metrics['scenario']}: samples of several phases; pass --phase for the growth per iteration",
              file=sys.stderr)
    elif len({s["i"] for s in tail}) > 1:
        trend = ["growth/iteration, KB"]
        for _, key in MEM_COLUMNS:
            points = [(s["i"], mem_value(s, key)) for s in tail]
            if any(y is None for _, y in points):
                trend.append("–")
            elif key == "threads":
                trend.append(f"{slope(points):+.2f}")
            else:
                trend.append(f"{slope(points) / 1024:+.1f}")
        rows.append(trend)
    print(f"{metrics['scenario']}, N={metrics['iterations']}, a sample every {metrics['every']} iterations")
    print_table(rows, headers, args.markdown)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    table = commands.add_parser("table", help="median statistics per scenario")
    table.add_argument("runs", nargs="+", metavar="RUN_DIR")
    table.add_argument("--compare", nargs="+", metavar="RUN_DIR")
    table.add_argument("--markdown", action="store_true")
    table.add_argument("--range", action="store_true", help="add min-max over the runs")
    table.add_argument("--all-columns", action="store_true", help="also avg/p90/worst for raster and build p90")
    table.set_defaults(handler=table_command)
    frames = commands.add_parser("frames", help="slowest frames of one scenario")
    frames.add_argument("timeline", metavar="TIMELINE_JSON")
    frames.add_argument("-n", type=int, default=10)
    frames.add_argument("--span", metavar="PREFIX", help="also show custom spans with this name prefix")
    frames.set_defaults(handler=frames_command)
    mem = commands.add_parser("mem", help="samples of a memory scenario")
    mem.add_argument("run", metavar="RUN_DIR")
    mem.add_argument("--phase", help="only the samples of this phase (and the baseline)")
    mem.add_argument("--rows", type=positive_int, default=12, help="at most this many samples (default: 12)")
    mem.add_argument("--markdown", action="store_true")
    mem.set_defaults(handler=mem_command)
    args = parser.parse_args()
    args.handler(args)


if __name__ == "__main__":
    sys.exit(main())
