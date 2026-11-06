"""Field by field comparison of two runs, and what `allowlist.toml` explains."""

from __future__ import annotations

import json
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from surfaces import EXERCISED, NOT_PORTED, REQUIRED_SURFACES, UNCOVERED

MISSING = "<missing>"
# TOML has no null, and fields often go from null to a value.
NULL = "<null>"
WILDCARD = "*"
GLOB_CHARACTERS = frozenset("*?[]{}")
ESCAPED_SEPARATOR = "%2F"
COMPARED = ("blocked", "steps", "barriers", "surfaces")


class BadAllowlist(Exception):
    pass


@dataclass(frozen=True)
class Difference:
    path: str
    left: Any
    right: Any

    def __str__(self) -> str:
        return f"{self.path}: {json.dumps(self.left, ensure_ascii=False)} != " + json.dumps(
            self.right, ensure_ascii=False
        )


@dataclass
class Allowance:
    """One difference somebody looked at and explained: a field and what each
    side shows there, so an entry never excuses more than what it explains. See
    `parse_path` for what `path` may say."""

    path: str
    why: str
    left: Any
    right: Any
    used: int = 0

    def __post_init__(self) -> None:
        self.segments = parse_path(self.path)

    def explains(self, difference: Difference) -> bool:
        return (
            matches(self.segments, difference.path.split("/"))
            and expected(self.left) == difference.left
            and expected(self.right) == difference.right
        )


def expected(value: Any) -> Any:
    return None if value == NULL else value


def parse_path(path: str) -> list[str]:
    """`*` stands for exactly one whole segment, such as a barrier or a room.
    The rest has to be spelled out, down to the field itself, and a path has to
    start at one of the parts of a run: an entry names a field, never an area."""
    segments = path.split("/")
    for segment in segments:
        if not segment or (segment != WILDCARD and GLOB_CHARACTERS & set(segment)):
            raise BadAllowlist(f"only a whole segment can be {WILDCARD}: {path}")
    if len(segments) < 2 or segments[0] not in COMPARED or segments[-1] == WILDCARD:
        raise BadAllowlist(f"a path goes from a part of a run to a field: {path}")
    return segments


def matches(segments: list[str], path: list[str]) -> bool:
    return len(segments) == len(path) and all(
        segment in (WILDCARD, actual) for segment, actual in zip(segments, path)
    )


def load_allowlist(path: Path) -> list[Allowance]:
    with open(path, "rb") as file:
        entries = tomllib.load(file).get("allow", [])
    allowances = []
    for entry in entries:
        missing = {"path", "why", "left", "right"} - set(entry)
        if missing or not str(entry["why"]).strip():
            raise BadAllowlist(f"an entry needs a path, both values and a why: {entry}")
        unknown = set(entry) - {"path", "why", "left", "right"}
        if unknown:
            raise BadAllowlist(f"unknown keys {sorted(unknown)} in {entry}")
        allowances.append(Allowance(**entry))
    return allowances


def flatten(value: Any, path: str, leaves: dict[str, Any]) -> None:
    """Dictionaries become paths; lists stay values, since their order is part
    of what is compared. Timelines and room lists are dictionaries by now, with
    their order in a list next to them. A `/` in a key stays inside its segment."""
    if isinstance(value, dict) and value:
        for key, item in value.items():
            segment = str(key).replace("/", ESCAPED_SEPARATOR)
            flatten(item, f"{path}/{segment}" if path else segment, leaves)
    else:
        leaves[path] = value


def differences(left: dict, right: dict) -> list[Difference]:
    left_leaves: dict[str, Any] = {}
    right_leaves: dict[str, Any] = {}
    flatten(left, "", left_leaves)
    flatten(right, "", right_leaves)
    found = []
    for path in sorted(left_leaves.keys() | right_leaves.keys()):
        left_value = left_leaves.get(path, MISSING)
        right_value = right_leaves.get(path, MISSING)
        if left_value != right_value:
            found.append(Difference(path, left_value, right_value))
    return found


def comparable(run: dict) -> dict:
    """What of a run's output takes part: not how it was produced."""
    return {key: run[key] for key in COMPARED}


def gaps(run: dict) -> list[str]:
    """What `run` should have gone through and did not. Two runs that agree on
    having done nothing have not shown that they agree on anything."""
    found = [
        f"step {index} {step['op']}: not ported"
        for index, step in run["steps"].items()
        if step.get("error") == NOT_PORTED
    ]
    for name in REQUIRED_SURFACES:
        surface = run["surfaces"].get(name) or {"state": UNCOVERED, "why": "not reached"}
        if surface["state"] != EXERCISED:
            found.append(f"surface {name}: {surface['why']}")
    return found


@dataclass
class Verdict:
    explained: list[tuple[Difference, Allowance]]
    unexplained: list[Difference]
    stale: list[Allowance]


def judge(left: dict, right: dict, allowances: list[Allowance]) -> Verdict:
    explained = []
    unexplained = []
    for difference in differences(comparable(left), comparable(right)):
        allowance = next((entry for entry in allowances if entry.explains(difference)), None)
        if allowance:
            allowance.used += 1
            explained.append((difference, allowance))
        else:
            unexplained.append(difference)
    return Verdict(explained, unexplained, [entry for entry in allowances if not entry.used])
