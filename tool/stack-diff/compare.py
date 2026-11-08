"""Field by field comparison of two runs, and what `allowlist.toml` explains."""

from __future__ import annotations

import copy
import json
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterator

from facts import WorkloadFacts
from normalize import Labels, content_of, rank_timestamps
from surfaces import EXERCISED, NOT_PORTED, REQUIRED_SURFACES, UNCOVERED

MISSING = "<missing>"
# TOML has no null, and fields often go from null to a value.
NULL = "<null>"
WILDCARD = "*"
GLOB_CHARACTERS = frozenset("*?[]{}")
ESCAPED_SEPARATOR = "%2F"
COMPARED = ("blocked", "steps", "barriers", "surfaces")
TIMELINE_KEYS = frozenset({"order", "readMarkerIndex", "items"})
REPEAT_MARK = "#"
REDACTED_THREAD_REPLY = "redactedThreadReply"
SIDES = ("left", "right")
BARRIER_ROOM = "room:"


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
    `parse_path` for what `path` may say.

    With `server`, it only holds between two runs on that server, and `right`
    may be `*`: what a server leaves one side without, the other shows whole."""

    path: str
    why: str
    left: Any
    right: Any
    server: str | None = None
    used: int = 0

    def __post_init__(self) -> None:
        self.segments = parse_path(self.path)
        if self.right == WILDCARD and not self.server:
            raise BadAllowlist(f"only an entry of one server takes any value: {self.path}")

    def explains(self, difference: Difference, _facts: WorkloadFacts) -> bool:
        return (
            matches(self.segments, difference.path.split("/"))
            and expected(self.left) == difference.left
            and (self.right == WILDCARD or expected(self.right) == difference.right)
        )


def barrier_and_room(path: list[str]) -> tuple[str, str] | None:
    """Of a path into a room or a timeline of a barrier. Rooms go by `room:x`
    there and timelines by `x`, the workload's name for either."""
    if len(path) < 4 or path[0] != "barriers":
        return None
    return path[1], path[3].removeprefix(BARRIER_ROOM)


UNREAD_GAPS = {"unreadMessages": "messages"}


@dataclass
class FactAllowance:
    """A count that is off by exactly what the workload says it should be, in
    the barrier and the room where it says so, and nowhere else."""

    path: str
    fact: str
    why: str
    used: int = 0

    def __post_init__(self) -> None:
        self.segments = parse_path(self.path)
        if self.fact not in UNREAD_GAPS:
            raise BadAllowlist(f"fact is one of {sorted(UNREAD_GAPS)}: {self.fact}")

    def explains(self, difference: Difference, facts: WorkloadFacts) -> bool:
        path = difference.path.split("/")
        place = barrier_and_room(path)
        if not place or not matches(self.segments, path):
            return False
        if not all(isinstance(side, int) for side in (difference.left, difference.right)):
            return False
        gap = getattr(facts.gap(*place), UNREAD_GAPS[self.fact])
        return gap > 0 and difference.left - difference.right == gap


@dataclass
class ItemAllowance:
    """An item of a timeline that only one side shows, which somebody looked at
    and explained: `field` is what it has to have set, so that only that kind of
    item is excused, and `fact` what the workload has to say about that very
    event. It comes out before the comparison, and with it what its being there
    did to the places of the others. A repeated item is never explained: showing
    an event twice is what is being looked for."""

    path: str
    side: str
    field: str
    fact: str
    why: str
    used: int = 0

    def __post_init__(self) -> None:
        self.segments = path_segments(self.path)
        if self.segments[0] not in COMPARED or len(self.segments) < 2:
            raise BadAllowlist(f"a path goes from a part of a run to a timeline: {self.path}")
        if self.side not in SIDES:
            raise BadAllowlist(f"side is one of {SIDES}: {self.side}")
        if self.fact != REDACTED_THREAD_REPLY:
            raise BadAllowlist(f"an item's fact is {REDACTED_THREAD_REPLY}: {self.fact}")

    def explains(
        self, path: str, side: str, key: str, item: dict, facts: WorkloadFacts
    ) -> bool:
        segments = path.split("/")
        place = barrier_and_room(segments)
        return (
            side == self.side
            and place is not None
            and matches(self.segments, segments)
            and (item.get(self.field) or content_of(item).get(self.field)) is not None
            and facts.is_redacted_thread_reply(*place, key)
        )


def expected(value: Any) -> Any:
    return None if value == NULL else value


def path_segments(path: str) -> list[str]:
    segments = path.split("/")
    for segment in segments:
        if not segment or (segment != WILDCARD and GLOB_CHARACTERS & set(segment)):
            raise BadAllowlist(f"only a whole segment can be {WILDCARD}: {path}")
    return segments


def parse_path(path: str) -> list[str]:
    """`*` stands for exactly one whole segment, such as a barrier or a room.
    The rest has to be spelled out, down to the field itself, and a path has to
    start at one of the parts of a run: an entry names a field, never an area."""
    segments = path_segments(path)
    if len(segments) < 2 or segments[0] not in COMPARED or segments[-1] == WILDCARD:
        raise BadAllowlist(f"a path goes from a part of a run to a field: {path}")
    return segments


def matches(segments: list[str], path: list[str]) -> bool:
    return len(segments) == len(path) and all(
        segment in (WILDCARD, actual) for segment, actual in zip(segments, path)
    )


def load_allowlist(path: Path) -> list[Allowance | FactAllowance | ItemAllowance]:
    with open(path, "rb") as file:
        document = tomllib.load(file)
    allowances: list[Allowance | FactAllowance | ItemAllowance] = []
    for entry in document.get("allow", []):
        missing = {"path", "why", "left", "right"} - set(entry)
        if missing or not str(entry["why"]).strip():
            raise BadAllowlist(f"an entry needs a path, both values and a why: {entry}")
        unknown = set(entry) - {"path", "why", "left", "right", "server"}
        if unknown:
            raise BadAllowlist(f"unknown keys {sorted(unknown)} in {entry}")
        allowances.append(Allowance(**entry))
    for entry in document.get("allow_fact", []):
        if set(entry) != {"path", "fact", "why"} or not str(entry["why"]).strip():
            raise BadAllowlist(f"a fact entry has a path, a fact and a why: {entry}")
        allowances.append(FactAllowance(**entry))
    for entry in document.get("allow_item", []):
        if set(entry) != {"path", "side", "field", "fact", "why"} or not str(entry["why"]).strip():
            raise BadAllowlist(f"an item entry has a path, a side, a field, a fact and a why: {entry}")
        allowances.append(ItemAllowance(**entry))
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


@dataclass(frozen=True)
class WindowLength:
    """A timeline one side shows further back than the other."""

    path: str
    left: int
    right: int


def is_timeline(value: Any) -> bool:
    return isinstance(value, dict) and value.keys() == TIMELINE_KEYS


def older_than_shared(order: list[str], other: list[str]) -> int:
    """How many of the oldest items of `order` the other side doesn't hold.

    They are only a longer window if they stop before everything both sides hold
    and none of them shows an event twice, which is what is being looked for."""
    shared = set(other)
    count = next((index for index, key in enumerate(order) if key in shared), len(order))
    return 0 if any(REPEAT_MARK in key for key in order[:count]) else count


def without_oldest(timeline: dict, count: int) -> None:
    for key in timeline["order"][:count]:
        del timeline["items"][key]
    del timeline["order"][:count]
    marker = timeline["readMarkerIndex"]
    if marker is not None:
        timeline["readMarkerIndex"] = marker - count if marker >= count else None


def rerank(timeline: dict) -> None:
    rank_timestamps(list(timeline["items"].values()), Labels(), newest_is_largest=False)


def trim_to_shared_tail(left: dict, right: dict, path: str) -> WindowLength | None:
    left_count = older_than_shared(left["order"], right["order"])
    right_count = older_than_shared(right["order"], left["order"])
    nothing_shared = left_count == len(left["order"]) or right_count == len(right["order"])
    if nothing_shared or not left_count + right_count:
        return None
    window = WindowLength(path, len(left["order"]), len(right["order"]))
    without_oldest(left, left_count)
    without_oldest(right, right_count)
    rerank(left)
    rerank(right)
    return window


def timeline_pairs(left: Any, right: Any, path: str = "") -> Iterator[tuple[str, dict, dict]]:
    if is_timeline(left) and is_timeline(right):
        yield path, left, right
    elif isinstance(left, dict) and isinstance(right, dict):
        for key in left.keys() & right.keys():
            yield from timeline_pairs(left[key], right[key], f"{path}/{key}" if path else key)


def without_item(timeline: dict, key: str) -> None:
    index = timeline["order"].index(key)
    del timeline["order"][index]
    del timeline["items"][key]
    marker = timeline["readMarkerIndex"]
    if marker is not None and marker > index:
        timeline["readMarkerIndex"] = marker - 1


def drop_explained_items(
    path: str,
    side: str,
    timeline: dict,
    other: dict,
    entries: list[ItemAllowance],
    facts: WorkloadFacts,
) -> list[tuple[str, ItemAllowance]]:
    dropped = []
    for key in [key for key in timeline["order"] if key not in other["items"]]:
        entry = next(
            (
                entry
                for entry in entries
                if entry.explains(path, side, key, timeline["items"][key], facts)
            ),
            None,
        )
        if entry:
            entry.used += 1
            without_item(timeline, key)
            dropped.append((f"{path}/items/{key}", entry))
    if dropped:
        rerank(timeline)
    return dropped


def drop_items(
    left: dict, right: dict, entries: list[ItemAllowance], facts: WorkloadFacts
) -> list[tuple[str, ItemAllowance]]:
    dropped = []
    for path, left_timeline, right_timeline in timeline_pairs(left, right):
        dropped += drop_explained_items(path, "left", left_timeline, right_timeline, entries, facts)
        dropped += drop_explained_items(path, "right", right_timeline, left_timeline, entries, facts)
    return dropped


def shared_tails(left: dict, right: dict) -> list[WindowLength]:
    """Cuts every timeline back to what both sides hold, counted from the newest,
    and says how long the windows were. What is left of a timeline is compared as
    ever, so an event missing from the middle, one more at the new end or a
    different order are still differences."""
    windows = []
    for path, left_timeline, right_timeline in timeline_pairs(left, right):
        window = trim_to_shared_tail(left_timeline, right_timeline, path)
        if window:
            windows.append(window)
    return sorted(windows, key=lambda window: window.path)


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
    explained: list[tuple[Difference, Allowance | FactAllowance]]
    unexplained: list[Difference]
    stale: list[Allowance | FactAllowance | ItemAllowance]
    windows: list[WindowLength]
    dropped: list[tuple[str, ItemAllowance]]


def holds_between(entry: Allowance | FactAllowance | ItemAllowance, left: dict, right: dict) -> bool:
    server = getattr(entry, "server", None)
    return server is None or server == left.get("server") == right.get("server")


def judge(
    left: dict,
    right: dict,
    allowances: list[Allowance | FactAllowance | ItemAllowance],
    shared_tail: bool = False,
    facts: WorkloadFacts | None = None,
) -> Verdict:
    facts = facts or WorkloadFacts()
    allowances = [entry for entry in allowances if holds_between(entry, left, right)]
    left, right = copy.deepcopy(comparable(left)), copy.deepcopy(comparable(right))
    fields = [entry for entry in allowances if not isinstance(entry, ItemAllowance)]
    items = [entry for entry in allowances if isinstance(entry, ItemAllowance)]
    dropped = drop_items(left, right, items, facts)
    windows = shared_tails(left, right) if shared_tail else []
    explained = []
    unexplained = []
    for difference in differences(left, right):
        allowance = next((entry for entry in fields if entry.explains(difference, facts)), None)
        if allowance:
            allowance.used += 1
            explained.append((difference, allowance))
        else:
            unexplained.append(difference)
    stale = [entry for entry in allowances if not entry.used]
    return Verdict(explained, unexplained, stale, windows, dropped)
