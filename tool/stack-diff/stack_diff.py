#!/usr/bin/env python3
"""Compares what two builds of the headless client show for one workload.

See README.md. Exit status: 0 agreement or everything explained, 1 unexplained
differences, 2 a run that could not finish or left a required surface uncovered,
which says nothing about agreement.
"""

from __future__ import annotations

import argparse
import json
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from compare import (  # noqa: E402
    BadAllowlist,
    Verdict,
    WindowLength,
    gaps,
    judge,
    load_allowlist,
)
from facts import WorkloadFacts, facts_of  # noqa: E402
from harness.homeservers import stop_cleanly_on_sigterm  # noqa: E402
from run import Options, execute, save  # noqa: E402
from workload import generate  # noqa: E402

ALLOWLIST = Path(__file__).resolve().parent / "allowlist.toml"
AGREEMENT, UNEXPLAINED, UNFINISHED = 0, 1, 2


def run_one(args: argparse.Namespace, binary: Path, directory: Path) -> dict:
    options = Options(
        binary=binary,
        peer_binary=args.peer_build or binary,
        seed=args.seed,
        length=args.length,
        server=args.server,
        directory=directory,
        continuwuity=args.continuwuity,
        synapse_image=args.synapse_image,
        stall_limit=args.stall_limit,
    )
    return execute(options, generate(args.seed, args.length))


def window_summary(windows: list[WindowLength]) -> str:
    longer_left = sum(window.left > window.right for window in windows)
    longest = max(windows, key=lambda window: abs(window.left - window.right))
    return (
        f"windows: {len(windows)} timelines differ in length, {longer_left} longer on the left, "
        f"{len(windows) - longer_left} on the right, at most {longest.left} against "
        f"{longest.right} at {longest.path}; only their shared tails were compared"
    )


def report(verdict: Verdict) -> int:
    for difference, allowance in verdict.explained:
        print(f"explained: {difference}\n    {allowance.why}")
    for path, allowance in verdict.dropped:
        print(f"explained: only the {allowance.side} shows {path}\n    {allowance.why}")
    for allowance in verdict.stale:
        print(f"unused allowlist entry: {allowance.path}")
    for difference in verdict.unexplained:
        print(f"DIFFERENT: {difference}")
    if verdict.windows:
        print(window_summary(verdict.windows))
    explained = len(verdict.explained) + len(verdict.dropped)
    print(f"{len(verdict.unexplained)} unexplained, {explained} explained")
    return UNEXPLAINED if verdict.unexplained else AGREEMENT


def print_open(run: dict) -> bool:
    """Says what `run` left open, and if it did."""
    if run["blocked"]:
        print(f"UNFINISHED: {run['build']}: {run['blocked']}")
        for line in run["log"]:
            print(f"    {line}")
    found = gaps(run)
    for gap in found:
        print(f"NOT COVERED: {run['build']}: {gap}")
    return bool(run["blocked"] or found)


def workload_facts(left: dict, right: dict) -> WorkloadFacts:
    """What the steps of the two runs say, which have to be the same steps."""
    workload = (left.get("seed"), left.get("length"))
    other = (right.get("seed"), right.get("length"))
    if workload != other:
        raise BadAllowlist(f"not the same workload: {workload} and {other}")
    if None in workload:
        return WorkloadFacts()
    return facts_of(generate(*workload))


def compare_results(
    left: dict, right: dict, allowlist: Path | None, shared_tail: bool = False
) -> int:
    still_open = [print_open(run) for run in (left, right)]
    allowances = load_allowlist(allowlist) if allowlist else []
    status = report(judge(left, right, allowances, shared_tail, workload_facts(left, right)))
    return UNFINISHED if any(still_open) else status


def command_run(args: argparse.Namespace) -> int:
    with tempfile.TemporaryDirectory(prefix="stack-diff-") as scratch:
        result = run_one(args, args.build, Path(scratch))
    save(result, args.out)
    return UNFINISHED if print_open(result) else AGREEMENT


def command_compare(args: argparse.Namespace) -> int:
    left = json.loads(args.left.read_text())
    right = json.loads(args.right.read_text())
    return compare_results(left, right, None if args.strict else args.allowlist, args.shared_tail)


def command_both(args: argparse.Namespace) -> int:
    with tempfile.TemporaryDirectory(prefix="stack-diff-") as scratch:
        left = run_one(args, args.left, Path(scratch) / "left")
        right = run_one(args, args.right, Path(scratch) / "right")
    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)
        save(left, args.out / "left.json")
        save(right, args.out / "right.json")
    return compare_results(left, right, None if args.strict else args.allowlist, args.shared_tail)


def add_run_options(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument(
        "--peer-build",
        type=Path,
        help="the encrypted peer of the surfaces; default: the build under test",
    )
    parser.add_argument("--length", type=int, default=60, help="steps between the barriers")
    parser.add_argument("--server", choices=("continuwuity", "synapse"), default="continuwuity")
    parser.add_argument("--continuwuity", type=Path, help="default: the pinned release")
    parser.add_argument("--synapse-image", help="a Complement image of Synapse")
    parser.add_argument(
        "--stall-limit",
        type=float,
        default=120.0,
        help="seconds of waiting after which a run is unfinished, exit status 2",
    )


def add_compare_options(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--allowlist", type=Path, default=ALLOWLIST)
    parser.add_argument(
        "--strict", action="store_true", help="ignore the allowlist, for two runs of one build"
    )
    parser.add_argument(
        "--shared-tail",
        action="store_true",
        help="where timelines differ in length, compare what both sides hold",
    )


def main() -> int:
    stop_cleanly_on_sigterm()
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)

    one = commands.add_parser("run", help="run one build and save what it showed")
    one.add_argument("--build", type=Path, required=True)
    one.add_argument("--out", type=Path, required=True)
    add_run_options(one)
    one.set_defaults(handler=command_run)

    compared = commands.add_parser("compare", help="compare two saved runs")
    compared.add_argument("left", type=Path)
    compared.add_argument("right", type=Path)
    add_compare_options(compared)
    compared.set_defaults(handler=command_compare)

    both = commands.add_parser("both", help="run two builds, each on a new homeserver, and compare")
    both.add_argument("--left", type=Path, required=True)
    both.add_argument("--right", type=Path, required=True)
    both.add_argument("--out", type=Path, help="directory to keep both runs in")
    add_run_options(both)
    add_compare_options(both)
    both.set_defaults(handler=command_both)

    args = parser.parse_args()
    try:
        return args.handler(args)
    except BadAllowlist as error:
        print(f"allowlist: {error}", file=sys.stderr)
        return UNFINISHED


if __name__ == "__main__":
    sys.exit(main())
