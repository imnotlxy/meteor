#!/usr/bin/env python3
"""Kills a client at every crash point and checks what survived it.

See README.md. Exit status: 0 every invariant held everywhere, 1 one was
violated, 2 something was not covered, which is neither a pass nor a failure.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import re
import shutil
import sys
import tempfile
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict
from pathlib import Path

TOOLS = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(TOOLS / "stack-diff"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from harness.headless import Launch  # noqa: E402
from harness.homeservers import (  # noqa: E402
    REGISTRATION_TOKEN,
    homeserver,
    stop_cleanly_on_sigterm,
)
from harness.matrix import register  # noqa: E402
from scenario import (  # noqa: E402
    HELD,
    INVARIANTS,
    PHASES,
    UNCOVERED,
    UNFINISHED,
    VIOLATED,
    Case,
    Outcome,
    Server,
    run_case,
)

DECLARATIONS = TOOLS.parent / "native/meteor-faults/src/lib.rs"
ALL_HELD, SOME_VIOLATED, NOT_COVERED = 0, 1, 2
SCENARIOS = ("queuedMessage", "sendAnswerLost", "historyGap")


def declared_points(source: Path) -> list[str]:
    """The points the code declares, from the list `crash_point!` is held to."""
    block = re.search(r"pub const POINTS[^=]*=\s*&\[(.*?)\];", source.read_text(), re.DOTALL)
    if not block:
        raise SystemExit(f"no POINTS in {source}")
    return re.findall(r'"([^"]+)"', block.group(1))


def enumerate_cases(trace: Path, wanted: str) -> Counter:
    """How often the dry run passed each point. Every passing is a case."""
    passings = Counter(trace.read_text().split()) if trace.exists() else Counter()
    return Counter(
        {point: count for point, count in passings.items() if fnmatch.fnmatchcase(point, wanted)}
    )


def cases_of(passings: dict[str, Counter]) -> list[tuple[str, str, int]]:
    return [
        (phase, point, passing)
        for phase in PHASES
        for point, count in sorted(passings[phase].items())
        for passing in range(1, count + 1)
    ]


class Matrix:
    def __init__(self, args: argparse.Namespace, server: Server, scratch: Path):
        self.args = args
        self.server = server
        self.scratch = scratch

    def launch(self, *env: tuple[str, str]) -> Launch:
        return Launch(self.args.build, env, self.args.stall_limit)

    def run(
        self,
        name: str,
        launches: dict[str, Launch],
        outcome: Outcome,
        scenario: str | None = None,
    ) -> Outcome:
        directory = self.scratch / name
        directory.mkdir()
        case = Case(name, self.server, directory, launches, self.launch(), outcome, scenario)
        run_case(case)
        if self.args.keep_failed and VIOLATED in outcome.invariants.values():
            shutil.copytree(directory, self.args.keep_failed / name, dirs_exist_ok=True)
        shutil.rmtree(directory, ignore_errors=True)
        print(f"{name} {outcome.name}: {outcome.invariants}", file=sys.stderr, flush=True)
        return outcome

    def dry_run(self) -> tuple[Outcome, dict[str, Path]]:
        traces = {phase: self.scratch / f"trace-{phase}" for phase in PHASES}
        launches = {
            phase: self.launch(("METEOR_CRASH_TRACE", str(trace)))
            for phase, trace in traces.items()
        }
        return self.run("dry", launches, Outcome(None, None)), traces

    def case(self, index: int, phase: str, point: str, passing: int) -> Outcome:
        armed = self.launch(("METEOR_CRASH_AT", f"{point}:{passing}"))
        launches = {other: self.launch() for other in PHASES} | {phase: armed}
        return self.run(f"c{index}", launches, Outcome(point, passing, phase))

    def scenario(self, index: int, name: str) -> Outcome:
        launches = dict.fromkeys(PHASES, self.launch())
        return self.run(f"s{index}", launches, Outcome("scenario", name), name)


def summarize(
    dry: Outcome,
    outcomes: list[Outcome],
    passings: dict[str, Counter],
    declared: list[str],
) -> dict:
    reached = {point for counts in passings.values() for point in counts}
    unreached = sorted(set(declared) - reached)
    fired = [outcome for outcome in outcomes if outcome.fired]
    unfired = [outcome for outcome in outcomes if not outcome.fired]
    invariants = {
        invariant: {
            str(key): value
            for key, value in Counter(
                outcome.invariants.get(invariant) for outcome in [dry, *outcomes]
            ).items()
        }
        for invariant in INVARIANTS
    }
    open_cases = [
        outcome
        for outcome in [dry, *outcomes]
        if {UNCOVERED, UNFINISHED} & set(outcome.invariants.values())
    ]
    return {
        "dryRun": asdict(dry),
        "passings": {phase: dict(counts) for phase, counts in passings.items()},
        "unreachedPoints": unreached,
        "cases": len(outcomes),
        "fired": len(fired),
        "unfired": [outcome.name for outcome in unfired],
        "open": [asdict(outcome) | {"name": outcome.name} for outcome in open_cases],
        "invariants": invariants,
        "failures": [
            asdict(outcome) | {"name": outcome.name}
            for outcome in [dry, *outcomes]
            if VIOLATED in outcome.invariants.values()
        ],
    }


def verdict(summary: dict) -> int:
    """Case by case: one violation fails the matrix, and one case that was left
    open keeps it from passing, however many others did."""
    if summary["failures"]:
        return SOME_VIOLATED
    never_held = [
        name for name, verdicts in summary["invariants"].items() if not verdicts.get(HELD)
    ]
    if (
        never_held
        or summary["open"]
        or summary["unreachedPoints"]
        or summary["unfired"]
        or not summary["fired"]
    ):
        return NOT_COVERED
    return ALL_HELD


def report(summary: dict) -> None:
    print(f"dry run: {summary['dryRun']['invariants']} {summary['dryRun']['details']}")
    print(f"passings: {summary['passings']}")
    print(f"cases: {summary['cases']}, fired: {summary['fired']}")
    for name, verdicts in summary["invariants"].items():
        status = "" if verdicts.get(HELD) or verdicts.get(VIOLATED) else "  NOT COVERED"
        print(f"  {name}: {verdicts}{status}")
    for point in summary["unreachedPoints"]:
        print(f"NOT COVERED: the workload never reaches {point}")
    for case in summary["unfired"]:
        print(f"NOT COVERED: {case} never fired")
    for case in summary["open"]:
        print(f"NOT COVERED: {case['name']} was left open: {case['details']}")
    for failure in summary["failures"]:
        print(f"VIOLATED at {failure['name']}: {failure['details']}")
        print(f"    died in: {failure['died_in_stage']}")


def only_case(text: str) -> tuple[str, str, int]:
    match = re.fullmatch(r"(.+):(\d+)@(\w+)", text)
    if not match or match.group(3) not in PHASES:
        raise SystemExit(f"--only takes <point>:<passing>@<phase>, not {text}")
    return match.group(3), match.group(1), int(match.group(2))


def run(args: argparse.Namespace, server_url: str, scratch: Path) -> dict:
    server = Server(server_url, REGISTRATION_TOKEN)
    matrix = Matrix(args, server, scratch)
    dry, traces = matrix.dry_run()
    passings = {phase: enumerate_cases(trace, args.points) for phase, trace in traces.items()}
    cases = [only_case(args.only)] if args.only else cases_of(passings)
    scenarios = [] if args.only else SCENARIOS
    with ThreadPoolExecutor(args.jobs) as pool:
        running = [pool.submit(matrix.scenario, n, name) for n, name in enumerate(scenarios)]
        running += [pool.submit(matrix.case, n, *case) for n, case in enumerate(cases)]
        outcomes = [future.result() for future in running]
    declared = [
        point for point in declared_points(args.declarations)
        if fnmatch.fnmatchcase(point, args.points)
    ]
    return summarize(dry, outcomes, passings, declared)


def main() -> int:
    stop_cleanly_on_sigterm()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", type=Path, required=True, help="built with crash points")
    parser.add_argument("--server", choices=("continuwuity", "synapse"), default="continuwuity")
    parser.add_argument("--continuwuity", type=Path, help="default: the pinned release")
    parser.add_argument("--synapse-image", help="a Complement image of Synapse")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--points", default="*", help="glob of the points to run")
    parser.add_argument("--only", help="one case, <point>:<passing>@<phase>, to reproduce it")
    parser.add_argument("--declarations", type=Path, default=DECLARATIONS)
    parser.add_argument("--out", type=Path, help="write the whole report here as JSON")
    parser.add_argument("--keep-failed", type=Path, help="keep the logs of failed cases here")
    parser.add_argument(
        "--stall-limit",
        type=float,
        default=60.0,
        help="seconds of silence after which a case is left unfinished, exit status 2",
    )
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="crash-matrix-") as scratch:
        scratch_path = Path(scratch)
        with homeserver(
            args.server, scratch_path / "server", args.continuwuity, args.synapse_image
        ) as server:
            # The first account of a new Continuwuity needs its one-time token.
            register(server.url, "admin", server.first_registration_token())
            summary = run(args, server.url, scratch_path)
    if args.out:
        args.out.write_text(json.dumps(summary, ensure_ascii=False, indent=1))
    report(summary)
    return verdict(summary)


if __name__ == "__main__":
    sys.exit(main())
